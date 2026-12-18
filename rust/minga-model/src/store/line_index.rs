//! The cumulative line index of a row store: each row's source-line count in a persistent B-tree whose nodes carry their row count and line sum, so the lines before any row, and the row that holds any line, are found by one walk from the root.
//!
//! **Shape.** A leaf holds up to [`LEAF_MAX`] counts and a branch up to [`BRANCH_MAX`] children, each behind an `Arc` that a clone shares, so a snapshot of the store costs one `Arc` increment and a change copies only the nodes on its path. Every node but the root has at least half its maximum, except a node that is its parent's only child, which happens only along the single chain of a small tree. The tree has a fixed depth, [`Top`]: seven levels of branches over the leaves. Each level is its own type (`Node<Node<..<Leaf>>>`) rather than one recursive node type, because the model's types are translated to Lean (`rust/proofs/README.md`), where a type that holds itself through an `Arc` is rejected. Each child of the root holds at least 2^29 rows once the root has more than one, so the root's own child list stays at a handful for any row count the wire can send (`u32`), and a walk reads at most `BRANCH_MAX` children per level.
//!
//! **One write path.** The index implements [`Seq`], so the store's one `splice` cuts and joins it in the same steps as the rows (`super::Spliced`). Splitting and joining touch the nodes along one path per level and settle any node the cut left below half by merging it with its neighbour, so a splice costs the depth of the tree times a node's width, whatever the window's row count.

use std::sync::Arc;

use crate::pure::anchor::LinePosition;
use crate::pure::seq::Seq;

/// The most counts a leaf holds.
const LEAF_MAX: usize = 64;
/// The most children a branch holds, except the root.
const BRANCH_MAX: usize = 32;

/// One level of the tree: a leaf of counts, or a branch of the level below.
trait Part: Clone + Default {
    /// The most entries a part of this level holds; a part with fewer than half is underfull.
    const MAX: usize;
    fn rows(&self) -> u64;
    fn lines(&self) -> u64;
    /// The number of entries: counts in a leaf, children in a branch.
    fn width(&self) -> usize;
    /// Keeps the first `at` rows and returns the rest. `0 < at < rows()`.
    fn split_rows(&mut self, at: u64) -> Self;
    /// Keeps the first `at` entries and returns the rest. `at <= width()`.
    fn split_width(&mut self, at: usize) -> Self;
    /// Appends `other`, settling the seam if a part on either side of it is underfull. The result may be wider than `MAX`; the parent splits it.
    fn append(&mut self, other: Self);
    /// The lines in the rows before row `at`. `at <= rows()`.
    fn lines_before(&self, at: u64) -> u64;
    /// The counting row whose lines include `line`, relative to this part. `line < lines()`.
    fn group_of_line(&self, line: u64) -> LinePosition;

    fn underfull(&self) -> bool {
        self.width() < Self::MAX / 2
    }
}

/// Up to [`LEAF_MAX`] rows' source-line counts.
#[derive(Clone, Debug, Default)]
struct Leaf {
    counts: Arc<Vec<u32>>,
    lines: u64,
}

fn sum(counts: &[u32]) -> u64 {
    counts.iter().map(|count| u64::from(*count)).sum()
}

impl Leaf {
    fn new(counts: Vec<u32>) -> Leaf {
        Leaf {
            lines: sum(&counts),
            counts: Arc::new(counts),
        }
    }
}

impl Part for Leaf {
    const MAX: usize = LEAF_MAX;

    fn rows(&self) -> u64 {
        self.counts.len() as u64
    }

    fn lines(&self) -> u64 {
        self.lines
    }

    fn width(&self) -> usize {
        self.counts.len()
    }

    fn split_rows(&mut self, at: u64) -> Leaf {
        self.split_width(at as usize)
    }

    fn split_width(&mut self, at: usize) -> Leaf {
        let right = Leaf::new(Arc::make_mut(&mut self.counts).split_off(at));
        self.lines -= right.lines;
        right
    }

    fn append(&mut self, other: Leaf) {
        Arc::make_mut(&mut self.counts).extend_from_slice(&other.counts);
        self.lines += other.lines;
    }

    fn lines_before(&self, at: u64) -> u64 {
        sum(&self.counts[..at as usize])
    }

    fn group_of_line(&self, line: u64) -> LinePosition {
        let mut lines_before = 0u64;
        for (index, count) in self.counts.iter().enumerate() {
            let count = u64::from(*count);
            if count > 0 && line - lines_before < count {
                return LinePosition {
                    index: index as u64,
                    lines_before,
                };
            }
            lines_before += count;
        }
        // `line < lines()` always finds a row; the end is what a caller that broke that would get.
        LinePosition {
            index: self.rows(),
            lines_before,
        }
    }
}

/// A branch: up to [`BRANCH_MAX`] parts of the level below, with their row count and line sum.
#[derive(Clone, Debug, Default)]
struct Node<C> {
    parts: Arc<Vec<C>>,
    rows: u64,
    lines: u64,
}

impl<C: Part> Node<C> {
    fn new(parts: Vec<C>) -> Node<C> {
        let mut node = Node {
            parts: Arc::new(parts),
            rows: 0,
            lines: 0,
        };
        node.recount();
        node
    }

    fn recount(&mut self) {
        self.rows = self.parts.iter().map(Part::rows).sum();
        self.lines = self.parts.iter().map(Part::lines).sum();
    }
}

/// Merges the part at `at` with a neighbour while it is underfull and has one, splitting the merged part in half when it is wider than `C::MAX`. A part merged with a neighbour that is at least half full is itself at least half full, and the halves of a part wider than `C::MAX` are too.
fn settle<C: Part>(parts: &mut Vec<C>, at: usize) {
    let mut at = at;
    while at < parts.len() && parts.len() > 1 && parts[at].underfull() {
        let left = at.saturating_sub(1);
        let right = parts.remove(left + 1);
        parts[left].append(right);
        if parts[left].width() > C::MAX {
            let half = parts[left].width() / 2;
            let tail = parts[left].split_width(half);
            parts.insert(left + 1, tail);
        }
        at = left;
    }
}

impl<C: Part> Part for Node<C> {
    const MAX: usize = BRANCH_MAX;

    fn rows(&self) -> u64 {
        self.rows
    }

    fn lines(&self) -> u64 {
        self.lines
    }

    fn width(&self) -> usize {
        self.parts.len()
    }

    fn split_rows(&mut self, at: u64) -> Node<C> {
        let parts = Arc::make_mut(&mut self.parts);
        let mut index = 0;
        let mut before = 0u64;
        while index + 1 < parts.len() && before + parts[index].rows() <= at {
            before += parts[index].rows();
            index += 1;
        }
        let mut right = if before == at {
            parts.split_off(index)
        } else {
            let tail = parts[index].split_rows(at - before);
            let mut right = parts.split_off(index + 1);
            right.insert(0, tail);
            right
        };
        settle(parts, parts.len().saturating_sub(1));
        settle(&mut right, 0);
        self.recount();
        Node::new(right)
    }

    fn split_width(&mut self, at: usize) -> Node<C> {
        let right = Node::new(Arc::make_mut(&mut self.parts).split_off(at));
        self.recount();
        right
    }

    fn append(&mut self, other: Node<C>) {
        if other.rows == 0 {
            return;
        }
        if self.rows == 0 {
            *self = other;
            return;
        }
        let parts = Arc::make_mut(&mut self.parts);
        let seam = parts.len();
        parts.extend(other.parts.iter().cloned());
        if parts[seam].underfull() {
            settle(parts, seam);
        } else {
            settle(parts, seam - 1);
        }
        self.rows += other.rows;
        self.lines += other.lines;
    }

    fn lines_before(&self, at: u64) -> u64 {
        let mut rows = 0u64;
        let mut lines = 0u64;
        for part in self.parts.iter() {
            if at < rows + part.rows() {
                return lines + part.lines_before(at - rows);
            }
            rows += part.rows();
            lines += part.lines();
        }
        lines
    }

    fn group_of_line(&self, line: u64) -> LinePosition {
        let mut rows = 0u64;
        let mut lines = 0u64;
        for part in self.parts.iter() {
            if line < lines + part.lines() {
                let inner = part.group_of_line(line - lines);
                return LinePosition {
                    index: rows + inner.index,
                    lines_before: lines + inner.lines_before,
                };
            }
            rows += part.rows();
            lines += part.lines();
        }
        LinePosition {
            index: rows,
            lines_before: lines,
        }
    }
}

/// Groups parts into as few branches as hold them, with widths as even as they can be, so every branch is at least half full when there is more than one.
fn group<C: Part>(parts: Vec<C>) -> Vec<Node<C>> {
    let count = parts.len();
    if count == 0 {
        return Vec::new();
    }
    let groups = count.div_ceil(BRANCH_MAX);
    let (base, extra) = (count / groups, count % groups);
    let mut out = Vec::with_capacity(groups);
    let mut parts = parts.into_iter();
    for index in 0..groups {
        let width = base + usize::from(index < extra);
        out.push(Node::new(parts.by_ref().take(width).collect()));
    }
    out
}

type N1 = Node<Leaf>;
type N2 = Node<N1>;
type N3 = Node<N2>;
type N4 = Node<N3>;
type N5 = Node<N4>;
type N6 = Node<N5>;
/// The root: a branch over six levels of branches over the leaves.
type Top = Node<N6>;

/// Each row's source-line count, in store order, with the sums that answer line queries in time logarithmic in the row count.
#[derive(Clone, Debug, Default)]
pub(super) struct LineIndex {
    top: Top,
}

impl LineIndex {
    /// Builds the index of `counts` bottom up, in one pass.
    pub(super) fn from_counts(counts: impl IntoIterator<Item = u32>) -> LineIndex {
        let counts: Vec<u32> = counts.into_iter().collect();
        if counts.is_empty() {
            return LineIndex::default();
        }
        let leaves = counts.len().div_ceil(LEAF_MAX);
        let (base, extra) = (counts.len() / leaves, counts.len() % leaves);
        let mut parts = Vec::with_capacity(leaves);
        let mut counts = counts.into_iter();
        for index in 0..leaves {
            let width = base + usize::from(index < extra);
            parts.push(Leaf::new(counts.by_ref().take(width).collect()));
        }
        let top = Node::new(group(group(group(group(group(group(parts)))))));
        LineIndex { top }
    }

    /// The sum of every row's source-line count.
    pub(super) fn line_total(&self) -> u64 {
        self.top.lines
    }

    /// The source lines in the rows before row `index`: the line total for an index at or past the end.
    pub(super) fn lines_before(&self, index: u64) -> u64 {
        if index >= self.top.rows {
            return self.top.lines;
        }
        self.top.lines_before(index)
    }

    /// The counting row whose lines include `line`, with the lines before it, or `None` when the rows hold no more than `line` lines.
    pub(super) fn group_of_line(&self, line: u64) -> Option<LinePosition> {
        (line < self.top.lines).then(|| self.top.group_of_line(line))
    }
}

impl Seq for LineIndex {
    fn length(&self) -> usize {
        self.top.rows as usize
    }

    fn split_tail(&mut self, at: usize) -> LineIndex {
        let at = at as u64;
        if at == 0 {
            return std::mem::take(self);
        }
        if at >= self.top.rows {
            return LineIndex::default();
        }
        LineIndex {
            top: self.top.split_rows(at),
        }
    }

    fn join(&mut self, other: LineIndex) {
        self.top.append(other.top);
    }

    fn overwrite(&mut self, at: usize, from: LineIndex) -> LineIndex {
        let mut replaced = self.split_tail(at);
        let rest = replaced.split_tail(from.length());
        self.join(from);
        self.join(rest);
        replaced
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;

    use minga_reference::generate::Rng;

    use super::*;
    use crate::pure::seq::splice;

    /// What the tests read off every node: whether it keeps the tree's rules, and where its shared parts live.
    trait Checked: Part {
        /// Whether the node is non-empty, holds the sums of its parts, is at most full, and its parts keep these rules and are at least half full unless one is its parent's only child.
        fn keeps_rules(&self) -> bool;
        /// The address of every shared allocation in the node and below it.
        fn allocations(&self, out: &mut Vec<usize>);
    }

    impl Checked for Leaf {
        fn keeps_rules(&self) -> bool {
            self.width() > 0 && self.width() <= LEAF_MAX && self.lines == sum(&self.counts)
        }

        fn allocations(&self, out: &mut Vec<usize>) {
            out.push(Arc::as_ptr(&self.counts) as usize);
        }
    }

    impl<C: Checked> Checked for Node<C> {
        fn keeps_rules(&self) -> bool {
            let only = self.parts.len() == 1;
            self.width() > 0
                && self.rows == self.parts.iter().map(Part::rows).sum::<u64>()
                && self.lines == self.parts.iter().map(Part::lines).sum::<u64>()
                && self
                    .parts
                    .iter()
                    .all(|part| (only || !part.underfull()) && part.keeps_rules())
        }

        fn allocations(&self, out: &mut Vec<usize>) {
            out.push(Arc::as_ptr(&self.parts) as usize);
            for part in self.parts.iter() {
                part.allocations(out);
            }
        }
    }

    /// Whether the index keeps the tree's rules. The root may be wider than a branch, but not for the row counts these tests use.
    fn balanced(index: &LineIndex) -> bool {
        index.top.rows == 0 || (index.top.width() <= BRANCH_MAX && index.top.keeps_rules())
    }

    fn allocations(index: &LineIndex) -> Vec<usize> {
        let mut out = Vec::new();
        if index.top.rows > 0 {
            index.top.allocations(&mut out);
        }
        out
    }

    fn counts(rng: &mut Rng, len: usize) -> Vec<u32> {
        (0..len)
            .map(|_| match rng.below(10) {
                0..=5 => 1,
                6 | 7 => 0,
                8 => 2 + rng.below(4) as u32,
                _ => rng.below(1_000) as u32,
            })
            .collect()
    }

    /// The oracle: the counting row that holds `line`, by a scan.
    fn group_by_scan(counts: &[u32], line: u64) -> Option<LinePosition> {
        let mut lines_before = 0u64;
        for (index, count) in counts.iter().enumerate() {
            let count = u64::from(*count);
            if count > 0 && line < lines_before + count {
                return Some(LinePosition {
                    index: index as u64,
                    lines_before,
                });
            }
            lines_before += count;
        }
        None
    }

    /// Both queries agree with prefix sums of `counts` at every row, or at `samples` random rows and lines when there are more rows than that.
    fn assert_matches(rng: &mut Rng, index: &LineIndex, counts: &[u32], samples: usize) {
        assert!(
            balanced(index),
            "the tree breaks its rules at {} rows",
            counts.len()
        );
        assert_eq!(index.length(), counts.len());
        let mut prefix = Vec::with_capacity(counts.len() + 1);
        let mut total = 0u64;
        for count in counts {
            prefix.push(total);
            total += u64::from(*count);
        }
        prefix.push(total);
        assert_eq!(index.line_total(), total);
        let rows: Vec<usize> = if counts.len() <= samples {
            (0..=counts.len() + 1).collect()
        } else {
            (0..samples)
                .map(|_| rng.below(counts.len() as u64 + 2) as usize)
                .chain([0, counts.len() - 1, counts.len()])
                .collect()
        };
        for row in rows {
            let want = prefix[row.min(counts.len())];
            assert_eq!(
                index.lines_before(row as u64),
                want,
                "lines before row {row}"
            );
        }
        let lines: Vec<u64> = if total <= samples as u64 {
            (0..=total + 1).collect()
        } else {
            (0..samples)
                .map(|_| rng.below(total + 2))
                .chain([0, total - 1, total])
                .collect()
        };
        for line in lines {
            assert_eq!(
                index.group_of_line(line),
                group_by_scan(counts, line),
                "group of line {line}"
            );
        }
    }

    #[test]
    fn building_keeps_every_count_and_the_tree_rules() {
        let mut rng = Rng::new(7);
        for len in [
            0, 1, 2, 31, 32, 33, 63, 64, 65, 127, 128, 129, 2_047, 2_048, 2_049, 70_000,
        ] {
            let counts = counts(&mut rng, len);
            let index = LineIndex::from_counts(counts.iter().copied());
            assert_matches(&mut rng, &index, &counts, 500);
        }
    }

    /// Generated splices through the store's one `splice`, on the index and on a plain `Vec` of the same counts: after each, both queries equal prefix sums of the counts, and the tree keeps its rules. The sequences start from up to 40,000 rows and insert and delete runs of up to 3,000, so cuts cross leaves and every level of branches the rows fill.
    #[test]
    fn generated_splices_keep_the_queries_equal_to_prefix_sums() {
        for seed in 0..12u64 {
            let mut rng = Rng::new(seed);
            let len = match seed % 4 {
                0 => rng.below(70) as usize,
                1 => rng.below(3_000) as usize,
                _ => rng.below(40_000) as usize,
            };
            let mut plain = counts(&mut rng, len);
            let mut index = LineIndex::from_counts(plain.iter().copied());
            for _ in 0..150 {
                let start = rng.below(plain.len() as u64 + 1) as usize;
                let left = plain.len() - start;
                let delete = match rng.below(4) {
                    0 => 0,
                    1 => rng.below(left.min(3) as u64 + 1) as usize,
                    2 => rng.below(left.min(3_000) as u64 + 1) as usize,
                    _ => rng.below(left as u64 + 1) as usize,
                };
                let insert_len = match rng.below(4) {
                    0 => 0,
                    1 => 1 + rng.below(3) as usize,
                    2 => rng.below(3_000) as usize,
                    _ => delete,
                };
                let inserted = counts(&mut rng, insert_len);
                let snapshot = index.clone();
                let snapshot_plain = plain.clone();
                let (next, removed) = splice(
                    index,
                    start,
                    delete,
                    LineIndex::from_counts(inserted.iter().copied()),
                )
                .expect("the range is inside the index");
                let (next_plain, removed_plain) =
                    splice(plain, start, delete, inserted).expect("the range is inside the counts");
                index = next;
                plain = next_plain;
                assert_matches(&mut rng, &removed, &removed_plain, 50);
                assert_matches(&mut rng, &index, &plain, 300);
                // The snapshot taken before the splice is untouched by it.
                assert_matches(&mut rng, &snapshot, &snapshot_plain, 50);
            }
        }
    }

    /// A splice copies only the nodes on its path, so the allocations a one-row splice creates beside a snapshot do not grow with the row count.
    #[test]
    fn a_splice_copies_the_same_few_nodes_whatever_the_row_count() {
        let mut rng = Rng::new(11);
        let mut fresh_by_size = Vec::new();
        for len in [1_000usize, 100_000, 1_000_000] {
            let index = LineIndex::from_counts(counts(&mut rng, len));
            let mut most = 0;
            for _ in 0..20 {
                let snapshot = index.clone();
                let before: HashSet<usize> = allocations(&snapshot).into_iter().collect();
                let start = rng.below(len as u64 - 1) as usize;
                let (after, _) = splice(
                    index.clone(),
                    start,
                    1,
                    LineIndex::from_counts([rng.below(3) as u32]),
                )
                .expect("the row is inside the index");
                let fresh = allocations(&after)
                    .into_iter()
                    .filter(|address| !before.contains(address))
                    .count();
                most = most.max(fresh);
                assert!(balanced(&after));
            }
            fresh_by_size.push((len, most));
        }
        // Seven levels of branches over the leaves: a splice makes about two new nodes on each level its path crosses, 11 to 14 here, against more than 30,000 nodes in the largest tree.
        for (len, most) in &fresh_by_size {
            assert!(
                *most <= 24,
                "a one-row splice of {len} rows made {most} new nodes: {fresh_by_size:?}"
            );
        }
    }
}
