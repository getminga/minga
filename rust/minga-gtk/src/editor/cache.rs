//! The per-row caches: shaped text and render nodes, keyed by row identity.
//!
//! The BEAM gives every row an id and a hash of its content, and two rows with the same pair are the same row (`docs/GUI_PROTOCOL.md`, 0x80 `content_hash`). So a row that did not change keeps its drawing however far it scrolled, and a frame that changes one row builds one. The widget keeps two caches with the same keys: shaped text, which only a font or scale change throws away, and render nodes, which a theme change throws away too, so recolouring never reshapes text.

use std::collections::HashMap;

/// A row's identity: the BEAM's row id and content hash.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct RowKey {
    /// The window's `content_epoch`: a new epoch discards every retained row (`docs/GUI_PROTOCOL.md`).
    pub content_epoch: u32,
    pub row_id: u64,
    pub content_hash: u32,
}

struct Entry<V> {
    value: V,
    last_used: u64,
}

/// A cache of one value per row, built on a miss and dropped least recently used first once it holds more than its capacity.
pub struct RowCache<V> {
    entries: HashMap<RowKey, Entry<V>>,
    capacity: usize,
    frame: u64,
    builds: u64,
}

impl<V: Clone> RowCache<V> {
    pub fn new(capacity: usize) -> RowCache<V> {
        RowCache {
            entries: HashMap::new(),
            capacity,
            frame: 0,
            builds: 0,
        }
    }

    /// Starts a frame: values used from here on count as used in it, and the previous frame's are kept even if eviction runs.
    pub fn begin_frame(&mut self) {
        self.frame += 1;
    }

    /// The cached value for `key`, building it with `build` on a miss.
    pub fn get_or_build(&mut self, key: RowKey, build: impl FnOnce() -> V) -> V {
        let frame = self.frame;
        if let Some(entry) = self.entries.get_mut(&key) {
            entry.last_used = frame;
            return entry.value.clone();
        }
        self.builds += 1;
        let value = build();
        self.entries.insert(
            key,
            Entry {
                value: value.clone(),
                last_used: frame,
            },
        );
        value
    }

    /// The cached value for `key`, if any, without building.
    pub fn peek(&self, key: &RowKey) -> Option<&V> {
        self.entries.get(key).map(|e| &e.value)
    }

    /// Drops the least recently used half once the cache holds more than its capacity. Values used in the current frame are never dropped.
    pub fn evict(&mut self) {
        if self.entries.len() <= self.capacity {
            return;
        }
        let mut ages: Vec<u64> = self.entries.values().map(|e| e.last_used).collect();
        let cut = ages.len() - self.capacity / 2;
        let (_, oldest_kept, _) = ages.select_nth_unstable(cut);
        let oldest_kept = (*oldest_kept).min(self.frame);
        self.entries.retain(|_, e| e.last_used >= oldest_kept);
    }

    /// Forgets every value, as a font or theme change needs.
    pub fn clear(&mut self) {
        self.entries.clear();
    }

    /// How many values were built since the cache was made.
    pub fn builds(&self) -> u64 {
        self.builds
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(id: u64, hash: u32) -> RowKey {
        RowKey {
            content_epoch: 0,
            row_id: id,
            content_hash: hash,
        }
    }

    /// One frame over `rows`: what a draw does.
    fn frame(cache: &mut RowCache<u64>, rows: &[RowKey]) {
        cache.begin_frame();
        for key in rows {
            cache.get_or_build(*key, || key.row_id);
        }
        cache.evict();
    }

    #[test]
    fn a_one_row_change_in_a_100000_row_window_builds_one_value() {
        let mut rows: Vec<RowKey> = (0..100_000).map(|i| key(i, 1)).collect();
        let mut cache = RowCache::new(200_000);
        frame(&mut cache, &rows);
        assert_eq!(cache.builds(), 100_000);
        rows[50_000].content_hash = 2;
        frame(&mut cache, &rows);
        assert_eq!(cache.builds(), 100_001);
    }

    #[test]
    fn eviction_keeps_the_rows_of_the_current_frame() {
        let mut cache = RowCache::new(4);
        frame(&mut cache, &[key(1, 0), key(2, 0), key(3, 0)]);
        frame(&mut cache, &[key(4, 0), key(5, 0), key(6, 0)]);
        assert!(cache.len() <= 4 + 3);
        for id in [4, 5, 6] {
            assert!(
                cache.peek(&key(id, 0)).is_some(),
                "row {id} was evicted while on screen"
            );
        }
        assert!(cache.peek(&key(1, 0)).is_none());
    }

    #[test]
    fn a_new_content_epoch_never_reuses_a_row() {
        let mut cache: RowCache<u32> = RowCache::new(8);
        cache.begin_frame();
        cache.get_or_build(key(1, 1), || 1);
        let next = RowKey {
            content_epoch: 1,
            ..key(1, 1)
        };
        cache.get_or_build(next, || 2);
        assert_eq!(cache.builds(), 2);
    }
}
