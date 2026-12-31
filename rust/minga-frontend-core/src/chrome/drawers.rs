//! The list drawers a frame leaves: structured list surfaces (`gui_structured_list`, 0xBB).
//!
//! Each structured list surface sends its rows once per `(surface_id, instance_id, offer)`, may append and prune with `replace_rows = 2`, and sends metadata-only updates with `replace_rows = 0`. Offer 0 hides only that `(surface_id, instance_id)`.

use std::{num::NonZeroU64, sync::Arc};

use imbl::Vector;
use minga_wire::generated::enums::{
    FrameRejectionReason, StructuredListControlKind, StructuredListPlacement,
    StructuredListSurface, StructuredListTone,
};
use minga_wire::generated::messages::{GuiStructuredList, StructuredListRow};

const REFUSED: FrameRejectionReason = FrameRejectionReason::DecodeFailure;
const FLAG_CONTIGUOUS_IDS: u8 = 0x20;
const CONTROL_DISABLED: u8 = 0x02;
const FILTER_OFFER: &[u8] = b"filter_offer";

/// One committed structured list surface: the last command that landed, its rows held apart in an `imbl::Vector` so appends and metadata updates share unchanged rows.
#[derive(Clone, Debug)]
pub struct StructuredListChrome {
    /// The command as sent, less its rows and validated inert metadata. Offer 0 hides the surface.
    pub drawer: GuiStructuredList,
    /// Authority for the focused snapshot filter, independent of the row offer.
    pub filter_offer: Option<NonZeroU64>,
    /// The rows of the offer: in strictly ascending non-zero id order.
    pub rows: Vector<Arc<StructuredListRow>>,
    /// Renewed only when a command replaces the rows or starts a new offer (never on keep or append).
    row_generation: Arc<()>,
    /// Renewed whenever a command replaces, prunes, or appends a row.
    rows_identity: Arc<()>,
}

impl Default for StructuredListChrome {
    fn default() -> Self {
        Self {
            drawer: GuiStructuredList::default(),
            filter_offer: None,
            rows: Vector::new(),
            row_generation: Arc::new(()),
            rows_identity: Arc::new(()),
        }
    }
}

impl PartialEq for StructuredListChrome {
    fn eq(&self, other: &Self) -> bool {
        self.filter_offer == other.filter_offer
            && self.drawer == other.drawer
            && self.rows == other.rows
    }
}

impl Eq for StructuredListChrome {}

impl StructuredListChrome {
    /// Whether the surface shows: offer 0 hides it.
    pub fn visible(&self) -> bool {
        self.drawer.offer != 0
    }

    /// The index of the exact row ID, if present in this surface.
    pub fn row_index(&self, id: u64) -> Option<usize> {
        let index = self.lower_bound(id);
        self.rows
            .get(index)
            .filter(|row| row.id == id)
            .map(|_| index)
    }

    /// The index of the first row at or after `id`, or the last row if none follows it.
    pub fn clamped_index(&self, id: u64) -> Option<usize> {
        let last = self.rows.len().checked_sub(1)?;
        Some(self.lower_bound(id).min(last))
    }

    /// Whether `self` and `other` hold the very rows: no command between them replaced, pruned, or appended a row.
    pub fn same_rows(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.rows_identity, &other.rows_identity)
    }

    /// Whether `self` and `other` derive from the same replacement, including after an append or prune.
    pub fn same_row_generation(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.row_generation, &other.row_generation)
    }

    fn lower_bound(&self, id: u64) -> usize {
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

/// Refuses a structured list whose `replace_rows` is outside `0..=2`, whose row ids are zero or fail to strictly ascend, or whose rows violate `contiguous_ids` / `first_retained_id`.
pub(super) fn check_structured_list(list: &GuiStructuredList) -> Result<(), FrameRejectionReason> {
    if list.surface_id == StructuredListSurface::SnapshotDrawer
        && (list.instance_id != 0
            || list.placement != StructuredListPlacement::Drawer
            || list.replace_rows > 1
            || (list.offer == 0 && list.focused != 0)
            || (list.replace_rows == 0 && (list.offer == 0 || !list.rows.is_empty()))
            || list.flags & FLAG_CONTIGUOUS_IDS != 0
            || list.first_retained_id != 0)
    {
        return Err(REFUSED);
    }
    if list.offer == 0 {
        return Ok(());
    }
    if list.replace_rows > 2 {
        return Err(REFUSED);
    }
    let mut previous = 0;
    for row in &list.rows {
        if row.id == 0 || row.id <= previous {
            return Err(REFUSED);
        }
        previous = row.id;
    }
    let contiguous = list.flags & FLAG_CONTIGUOUS_IDS != 0;
    if list.surface_id == StructuredListSurface::InstallOutput && !contiguous {
        return Err(REFUSED);
    }
    if contiguous {
        if list.first_retained_id == 0 {
            return Err(REFUSED);
        }
        let consecutive = list
            .rows
            .windows(2)
            .all(|pair| pair[0].id != u64::MAX && pair[1].id == pair[0].id + 1);
        if !consecutive {
            return Err(REFUSED);
        }
        if let Some(first) = list.rows.first() {
            if list.replace_rows == 1 && first.id != list.first_retained_id {
                return Err(REFUSED);
            }
            if list.replace_rows == 2 && first.id < list.first_retained_id {
                return Err(REFUSED);
            }
        }
    } else if list.replace_rows == 2
        && list
            .rows
            .first()
            .is_some_and(|first| first.id < list.first_retained_id)
    {
        return Err(REFUSED);
    }
    Ok(())
}

fn snapshot_filter_offer(
    list: &GuiStructuredList,
) -> Result<Option<NonZeroU64>, FrameRejectionReason> {
    if list.surface_id != StructuredListSurface::SnapshotDrawer {
        return Ok(None);
    }
    let mut records = list
        .controls
        .iter()
        .filter(|control| control.action_id == FILTER_OFFER);
    let record = records.next();
    if records.next().is_some()
        || list.hints.iter().any(|hint| hint.action_id == FILTER_OFFER)
        || list.banner.action_id == FILTER_OFFER
        || list
            .empty
            .actions
            .iter()
            .any(|action| action.id == FILTER_OFFER)
        || list.rows.iter().any(|row| {
            row.actions
                .iter()
                .any(|control| control.action_id == FILTER_OFFER)
        })
    {
        return Err(REFUSED);
    }

    let requires_offer = list.offer != 0
        && list.focused != 0
        && list
            .controls
            .iter()
            .filter(|control| {
                control.kind == StructuredListControlKind::Filter
                    && control.action_id == b"set_query"
                    && control.flags & CONTROL_DISABLED == 0
            })
            .count()
            == 1;
    match (requires_offer, record) {
        (false, None) => Ok(None),
        (true, Some(record))
            if record.kind == StructuredListControlKind::Filter
                && record.flags == CONTROL_DISABLED
                && record.tone == StructuredListTone::None
                && record.key.is_empty()
                && record.label.is_empty()
                && record.accessibility_label.is_empty() =>
        {
            let bytes = &record.value;
            if !matches!(bytes.first(), Some(b'1'..=b'9')) || !bytes.iter().all(u8::is_ascii_digit)
            {
                return Err(REFUSED);
            }
            let value = std::str::from_utf8(bytes).map_err(|_| REFUSED)?;
            value.parse().map(Some).map_err(|_| REFUSED)
        }
        _ => Err(REFUSED),
    }
}

/// The structured list `list` leaves on top of `current` for the same `(surface_id, instance_id)`.
pub(super) fn stage_structured_list(
    current: Option<&Arc<StructuredListChrome>>,
    list: &GuiStructuredList,
) -> Result<Arc<StructuredListChrome>, FrameRejectionReason> {
    let filter_offer = snapshot_filter_offer(list)?;
    let (rows, row_generation, rows_identity) = if list.offer == 0 {
        (Vector::new(), Arc::new(()), Arc::new(()))
    } else {
        match list.replace_rows {
            0 => {
                if let Some(held) = current.filter(|held| {
                    held.drawer.surface_id == list.surface_id
                        && held.drawer.instance_id == list.instance_id
                        && held.drawer.offer == list.offer
                }) {
                    (
                        held.rows.clone(),
                        Arc::clone(&held.row_generation),
                        Arc::clone(&held.rows_identity),
                    )
                } else if list.surface_id == StructuredListSurface::SnapshotDrawer {
                    return Err(REFUSED);
                } else {
                    (Vector::new(), Arc::new(()), Arc::new(()))
                }
            }
            1 => (
                list.rows.iter().cloned().map(Arc::new).collect(),
                Arc::new(()),
                Arc::new(()),
            ),
            2 => {
                let held = current
                    .filter(|held| {
                        held.visible()
                            && held.drawer.surface_id == list.surface_id
                            && held.drawer.instance_id == list.instance_id
                            && held.drawer.offer == list.offer
                    })
                    .ok_or(REFUSED)?;
                let (rows, changed) = append_rows(held, list)?;
                let rows_identity = if changed {
                    Arc::new(())
                } else {
                    Arc::clone(&held.rows_identity)
                };
                (rows, Arc::clone(&held.row_generation), rows_identity)
            }
            _ => return Err(REFUSED),
        }
    };
    let mut drawer = clone_without_rows(list);
    if filter_offer.is_some() {
        drawer
            .controls
            .retain(|control| control.action_id != FILTER_OFFER);
    }
    Ok(Arc::new(StructuredListChrome {
        drawer,
        filter_offer,
        rows,
        row_generation,
        rows_identity,
    }))
}

fn append_rows(
    held: &StructuredListChrome,
    list: &GuiStructuredList,
) -> Result<(Vector<Arc<StructuredListRow>>, bool), FrameRejectionReason> {
    let contiguous = list.flags & FLAG_CONTIGUOUS_IDS != 0;
    let pruned = held
        .rows
        .front()
        .is_some_and(|row| row.id < list.first_retained_id);
    let mut rows = if pruned {
        held.rows
            .clone()
            .split_off(held.lower_bound(list.first_retained_id))
    } else {
        held.rows.clone()
    };

    if contiguous {
        if let Some(first) = list.rows.first() {
            let expected = match rows.back() {
                Some(back) => back.id.checked_add(1).ok_or(REFUSED)?,
                None => list.first_retained_id,
            };
            if first.id != expected {
                return Err(REFUSED);
            }
        }
        let appended = !list.rows.is_empty();
        rows.extend(list.rows.iter().cloned().map(Arc::new));
        Ok((rows, pruned || appended))
    } else {
        // Gap-tolerant append: a replay may include rows already retained.
        let last_id = rows.back().map_or(0, |row| row.id);
        let append_from = list.rows.partition_point(|row| row.id <= last_id);
        let appended = append_from < list.rows.len();
        rows.extend(list.rows[append_from..].iter().cloned().map(Arc::new));
        Ok((rows, pruned || appended))
    }
}

fn clone_without_rows(list: &GuiStructuredList) -> GuiStructuredList {
    let mut copy = list.clone();
    copy.rows.clear();
    copy
}
