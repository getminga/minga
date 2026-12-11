//! The splice the model's stores share, on a `Vec` and on an `imbl::Vector`.
//!
//! `minga_model::pure::seq::splice` is written once over the `Seq` trait. The Lean theorem `pure.seq.splice.spec` (`../lean/MingaModelProofs/ModelPure.lean`) proves what it returns on a `Vec`. Aeneas cannot see inside `imbl`, so nothing is proved about the `imbl::Vector` form the model runs. The tests here close that gap by testing: for the same input, the two forms return the same items, and both return what the theorem states.
//!
//! An `imbl::Vector` keeps up to 64 items inline and then becomes a tree of 64-item chunks, and a split or a join rebalances the chunks where they meet. So the sequences here run from empty to a few thousand items, and each splice is applied to the result of the last one, which is how a tree gets its uneven shapes.

use imbl::Vector;
use minga_model::pure::seq::splice;

/// What the theorem says a splice returns: the new sequence and the removed items, or `None` when the range is not inside `seq`.
pub fn plain_splice(
    seq: &[u32],
    start: usize,
    delete: usize,
    inserted: &[u32],
) -> Option<(Vec<u32>, Vec<u32>)> {
    if start > seq.len() || delete > seq.len() - start {
        return None;
    }
    let mut result = seq[..start].to_vec();
    result.extend_from_slice(inserted);
    result.extend_from_slice(&seq[start + delete..]);
    Some((result, seq[start..start + delete].to_vec()))
}

/// The splice on a `Vec`, the form the theorem is about.
pub fn vec_splice(
    seq: &[u32],
    start: usize,
    delete: usize,
    inserted: &[u32],
) -> Option<(Vec<u32>, Vec<u32>)> {
    splice(seq.to_vec(), start, delete, inserted.to_vec())
}

/// The splice on an `imbl::Vector`, the form the model runs, with its results copied out.
pub fn imbl_splice(
    seq: &Vector<u32>,
    start: usize,
    delete: usize,
    inserted: &[u32],
) -> Option<(Vector<u32>, Vec<u32>)> {
    let inserted: Vector<u32> = inserted.iter().copied().collect();
    splice(seq.clone(), start, delete, inserted)
        .map(|(result, removed)| (result, removed.into_iter().collect()))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A small fixed-seed generator (xorshift64*), so a failure names a case that can be run again.
    struct Random(u64);

    impl Random {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 >> 12;
            self.0 ^= self.0 << 25;
            self.0 ^= self.0 >> 27;
            self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }

        /// A number from 0 to `bound`, both included.
        fn up_to(&mut self, bound: usize) -> usize {
            (self.next() % (bound as u64 + 1)) as usize
        }
    }

    /// Splice sizes that sit on and around the 64-item chunk size, and a few that span many chunks.
    const SIZES: [usize; 12] = [0, 1, 2, 7, 63, 64, 65, 127, 128, 129, 300, 1000];

    fn size(random: &mut Random) -> usize {
        SIZES[random.up_to(SIZES.len() - 1)]
    }

    #[test]
    fn every_small_splice_is_the_plain_splice() {
        for len in 0..=9u32 {
            let seq: Vec<u32> = (0..len).collect();
            let shared: Vector<u32> = seq.iter().copied().collect();
            for count in 0..=4u32 {
                let inserted: Vec<u32> = (100..100 + count).collect();
                for start in 0..=len as usize + 1 {
                    for delete in 0..=len as usize + 1 {
                        let want = plain_splice(&seq, start, delete, &inserted);
                        assert_eq!(vec_splice(&seq, start, delete, &inserted), want);
                        let got = imbl_splice(&shared, start, delete, &inserted)
                            .map(|(result, removed)| (result.into_iter().collect(), removed));
                        assert_eq!(
                            got, want,
                            "len {len} start {start} delete {delete} insert {count}"
                        );
                    }
                }
            }
        }
    }

    /// Runs of splices, each on the result of the last, on sequences that cross many chunks.
    #[test]
    fn chained_splices_across_chunks_are_the_plain_splice() {
        for seed in 1..=40u64 {
            let mut random = Random(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15));
            let mut next_item = 0u32;
            let mut fresh = |count: usize| -> Vec<u32> {
                let items = (next_item..next_item + count as u32).collect();
                next_item += count as u32;
                items
            };
            let mut seq = fresh(size(&mut random));
            let mut shared: Vector<u32> = seq.iter().copied().collect();
            for step in 0..120 {
                // One splice in eight is out of range on purpose.
                let out_of_range = random.up_to(7) == 0;
                let start = if out_of_range {
                    random.up_to(seq.len() + 2)
                } else {
                    random.up_to(seq.len())
                };
                let room = seq.len().saturating_sub(start);
                let delete = if out_of_range {
                    room + 1 + random.up_to(2)
                } else {
                    size(&mut random).min(room)
                };
                let inserted = fresh(size(&mut random));
                let want = plain_splice(&seq, start, delete, &inserted);
                assert_eq!(
                    vec_splice(&seq, start, delete, &inserted),
                    want,
                    "seed {seed} step {step}"
                );
                let got = imbl_splice(&shared, start, delete, &inserted);
                let copied = got
                    .as_ref()
                    .map(|(result, removed)| (result.iter().copied().collect(), removed.clone()));
                assert_eq!(
                    copied,
                    want,
                    "seed {seed} step {step}: len {} start {start} delete {delete} insert {}",
                    seq.len(),
                    inserted.len()
                );
                if let (Some((result, _)), Some((plain, _))) = (got, want) {
                    shared = result;
                    seq = plain;
                }
                // Keep the sequence from growing without bound, with one more splice that is checked the same way.
                if seq.len() > 6000 {
                    let keep = random.up_to(200);
                    let delete = seq.len() - keep;
                    let want = plain_splice(&seq, 0, delete, &[]);
                    let got = imbl_splice(&shared, 0, delete, &[]);
                    let copied = got.as_ref().map(|(result, removed)| {
                        (result.iter().copied().collect(), removed.clone())
                    });
                    assert_eq!(copied, want, "seed {seed} step {step}: trim to {keep}");
                    if let (Some((result, _)), Some((plain, _))) = (got, want) {
                        shared = result;
                        seq = plain;
                    }
                }
            }
        }
    }
}
