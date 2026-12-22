//! The list drawers a frame leaves: structured list surfaces (`gui_structured_list`, 0xBB) and output (`gui_output_drawer`, 0xB4).
//!
//! Each structured list surface sends its rows once per `(surface_id, offer)` and then only what changed, so a command with `replace_rows` 0 keeps the rows held for the same `(surface_id, offer)`. Offer 0 hides only that `surface_id`. The core refuses only rows whose ids are zero or fail to ascend (`docs/GUI_PROTOCOL.md`, 0xBB). The output drawer's rows are kept by [`super::OutputDrawer`], which the GTK frontend reads too; only its refusal lives here.

use std::sync::Arc;

use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{GuiOutputDrawer, GuiStructuredList, StructuredListRow};

const REFUSED: FrameRejectionReason = FrameRejectionReason::DecodeFailure;

/// One committed structured list surface: the last command that landed, its rows held apart so a metadata update shares them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct StructuredListChrome {
    /// The command as sent, less its rows, which are in `rows`. Offer 0 is the hidden surface.
    pub drawer: GuiStructuredList,
    /// The rows of the offer: the last replacement's, kept by every metadata update since for the same `(surface_id, offer)`.
    pub rows: Arc<Vec<StructuredListRow>>,
}

impl StructuredListChrome {
    /// Whether the surface shows: offer 0 hides it.
    pub fn visible(&self) -> bool {
        self.drawer.offer != 0
    }
}

/// Refuses a structured list whose row ids are zero or do not strictly ascend (`docs/GUI_PROTOCOL.md`, 0xBB). Every other value is accepted: `replace_rows` above 1 replaces, rows on a metadata update are ignored, non-zero `focused` is treated as set, and unknown flag bits are ignored.
pub(super) fn check_structured_list(list: &GuiStructuredList) -> Result<(), FrameRejectionReason> {
    let mut previous = 0;
    for row in &list.rows {
        if row.id == 0 || row.id <= previous {
            return Err(REFUSED);
        }
        previous = row.id;
    }
    Ok(())
}

/// Refuses an output drawer whose rows do not ascend from `first_retained_id` (`docs/GUI_PROTOCOL.md`, 0xB4: later packets remove ids older than `first_retained_id` and append newer rows); the drawer finds, prunes and appends rows by id order. Every other value is accepted: a flag above 1 reads as set, an anchor while following is ignored because following wins, a hidden drawer's rows and scroll position are dropped with it, an anchor below `first_retained_id` clamps to the next matching row, and a level or subsystem the frontend does not know draws as unknown.
pub(super) fn check_output_drawer(drawer: &GuiOutputDrawer) -> Result<(), FrameRejectionReason> {
    let mut previous = 0;
    for row in &drawer.rows {
        if row.id <= previous || row.id < drawer.first_retained_id {
            return Err(REFUSED);
        }
        previous = row.id;
    }
    Ok(())
}

/// The structured list `list` leaves on top of `current` for the same `surface_id`. Offer 0 hides the surface. A replacement installs its rows; otherwise the surface keeps the rows it holds for the same `(surface_id, offer)`, and holds none for another offer.
pub(super) fn stage_structured_list(
    current: Option<&Arc<StructuredListChrome>>,
    list: &GuiStructuredList,
) -> Option<Arc<StructuredListChrome>> {
    let rows = if list.offer == 0 {
        Arc::default()
    } else if list.replace_rows != 0 {
        Arc::new(list.rows.clone())
    } else {
        current
            .filter(|held| {
                held.drawer.surface_id == list.surface_id && held.drawer.offer == list.offer
            })
            .map_or_else(Arc::default, |held| Arc::clone(&held.rows))
    };
    Some(Arc::new(StructuredListChrome {
        drawer: clone_without_rows(list),
        rows,
    }))
}

fn clone_without_rows(list: &GuiStructuredList) -> GuiStructuredList {
    GuiStructuredList {
        surface_id: list.surface_id,
        placement: list.placement,
        offer: list.offer,
        focused: list.focused,
        flags: list.flags,
        selected_id: list.selected_id,
        current_id: list.current_id,
        title: list.title.clone(),
        hints: list.hints.clone(),
        empty: list.empty.clone(),
        replace_rows: list.replace_rows,
        rows: Vec::new(),
    }
}
