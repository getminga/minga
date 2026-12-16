use std::sync::Arc;

use imbl::Vector;
use minga_wire::generated::messages::{GuiOutputDrawer, OutputDrawerRow};

/// An output offer and its committed, BEAM-filtered rows in ascending ID order.
#[derive(Debug)]
pub struct OutputDrawer {
    /// The latest drawer command's metadata, with `rows` always empty.
    pub presentation: GuiOutputDrawer,
    pub rows: Vector<Arc<OutputDrawerRow>>,
    row_generation: Arc<()>,
}

impl OutputDrawer {
    pub(super) fn stage(previous: Option<&Self>, update: &GuiOutputDrawer) -> Option<Self> {
        if update.offer == 0 || update.stream_instance == 0 {
            return None;
        }

        let (rows, row_generation) = if update.replace_rows != 0 {
            (
                update.rows.iter().cloned().map(Arc::new).collect(),
                Arc::new(()),
            )
        } else {
            let previous = previous.filter(|drawer| {
                let current = &drawer.presentation;
                current.offer == update.offer
                    && current.stream_instance == update.stream_instance
                    && current.level_mask == update.level_mask
                    && current.subsystem_mask == update.subsystem_mask
                    && current.query == update.query
            })?;
            (
                previous.retain_rows(update),
                previous.row_generation.clone(),
            )
        };

        Some(Self {
            presentation: GuiOutputDrawer {
                offer: update.offer,
                stream_instance: update.stream_instance,
                focused: update.focused,
                title: update.title.clone(),
                level_mask: update.level_mask,
                subsystem_mask: update.subsystem_mask,
                query: update.query.clone(),
                selected_id: update.selected_id,
                follow: update.follow,
                height_percent: update.height_percent,
                replace_rows: update.replace_rows,
                first_retained_id: update.first_retained_id,
                rows: Vec::new(),
                anchor_id: update.anchor_id,
                resume_generation: update.resume_generation,
                scroll_sequence: update.scroll_sequence,
                level_label: update.level_label.clone(),
                subsystem_label: update.subsystem_label.clone(),
                filters_changed: update.filters_changed,
            },
            rows,
            row_generation,
        })
    }

    fn retain_rows(&self, update: &GuiOutputDrawer) -> Vector<Arc<OutputDrawerRow>> {
        let mut rows = self.rows.clone();
        if rows
            .front()
            .is_some_and(|row| row.id < update.first_retained_id)
        {
            rows = rows.split_off(self.lower_bound(update.first_retained_id));
        }

        // A replay can include rows the drawer has already appended.
        let last_id = rows.back().map_or(0, |row| row.id);
        let append_from = update.rows.partition_point(|row| row.id <= last_id);
        rows.extend(update.rows[append_from..].iter().cloned().map(Arc::new));
        rows
    }

    /// The index of the exact row ID, if it is still in this output offer.
    pub fn row_index(&self, id: u32) -> Option<usize> {
        let index = self.lower_bound(id);
        self.rows
            .get(index)
            .filter(|row| row.id == id)
            .map(|_| index)
    }

    /// The index of the first row at or after `id`, or the last row if none follows it.
    pub fn clamped_index(&self, id: u32) -> Option<usize> {
        let last = self.rows.len().checked_sub(1)?;
        Some(self.lower_bound(id).min(last))
    }

    /// Whether the rows still derive from the same replacement, including after a prune or append.
    pub fn same_row_generation(&self, old: &Self) -> bool {
        Arc::ptr_eq(&self.row_generation, &old.row_generation)
    }

    fn lower_bound(&self, id: u32) -> usize {
        let mut low = 0;
        let mut high = self.rows.len();
        while low < high {
            let middle = low + (high - low) / 2;
            if self.rows[middle].id < id {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        low
    }
}
