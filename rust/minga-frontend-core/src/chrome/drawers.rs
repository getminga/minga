//! The list drawers a frame leaves: diagnostics (`gui_diagnostics_drawer`, 0xB3), quickfix (`gui_quickfix_drawer`, 0xB5) and output (`gui_output_drawer`, 0xB4).
//!
//! Each drawer sends its rows once per offer and then only what changed, so a command with `replace_rows` 0 is applied to the drawer the chrome already holds, including one an earlier command in the same frame left. Diagnostics and quickfix always take the command's offer and metadata, so offer 0 hides them and a new offer opens them; they keep their rows only when the offer matches and otherwise hold none. The output drawer's rows are kept by [`super::OutputDrawer`], which the GTK frontend reads too; only its refusal lives here. The core refuses only rows whose ids break the order the protocol gives them.

use std::sync::Arc;

use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{
    DiagnosticsDrawerRow, GuiDiagnosticsDrawer, GuiOutputDrawer, GuiQuickfixDrawer,
    QuickfixDrawerRow,
};

const REFUSED: FrameRejectionReason = FrameRejectionReason::DecodeFailure;

/// The committed diagnostics drawer: the last command that landed, its rows held apart so a metadata update shares them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DiagnosticsDrawerChrome {
    /// The command as sent, less its rows, which are in `rows`. Offer 0 is the hidden drawer.
    pub drawer: GuiDiagnosticsDrawer,
    /// The rows of the offer: the last replacement's, kept by every metadata update since.
    pub rows: Arc<Vec<DiagnosticsDrawerRow>>,
}

impl DiagnosticsDrawerChrome {
    /// Whether the drawer shows: offer 0 hides it.
    pub fn visible(&self) -> bool {
        self.drawer.offer != 0
    }
}

/// The committed quickfix drawer: the last command that landed, its rows held apart so a metadata update shares them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct QuickfixDrawerChrome {
    /// The command as sent, less its rows, which are in `rows`. Offer 0 is the hidden drawer.
    pub drawer: GuiQuickfixDrawer,
    /// The rows of the offer: the last replacement's, kept by every metadata update since. A row's id is its index plus one.
    pub rows: Arc<Vec<QuickfixDrawerRow>>,
}

impl QuickfixDrawerChrome {
    /// Whether the drawer shows: offer 0 hides it.
    pub fn visible(&self) -> bool {
        self.drawer.offer != 0
    }
}

/// Refuses a diagnostics drawer whose row ids do not ascend (`docs/GUI_PROTOCOL.md`, 0xB3: "IDs increase in document order"); the frontend names rows by id. Every other value is accepted: `replace_rows` above 1 replaces, rows on a metadata update are ignored because the drawer keeps the rows it holds, and a severity outside 1 to 4 draws as a hint.
pub(super) fn check_diagnostics_drawer(
    drawer: &GuiDiagnosticsDrawer,
) -> Result<(), FrameRejectionReason> {
    let mut previous = 0;
    for row in &drawer.rows {
        if row.id <= previous {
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

/// The diagnostics drawer `drawer` leaves on top of `current`. The command always lands, so offer 0 hides the drawer and a new offer opens it whatever its replace flag (`docs/GUI_PROTOCOL.md`, 0xB3). A replacement installs its rows; otherwise the drawer keeps the rows it holds for the same offer, and has none for another offer. No drawer held is the hidden drawer, offer 0 with no rows.
pub(super) fn stage_diagnostics_drawer(
    current: Option<&Arc<DiagnosticsDrawerChrome>>,
    drawer: &GuiDiagnosticsDrawer,
) -> Option<Arc<DiagnosticsDrawerChrome>> {
    let rows = if drawer.replace_rows != 0 {
        Arc::new(drawer.rows.clone())
    } else {
        current
            .filter(|held| held.drawer.offer == drawer.offer)
            .map_or_else(Arc::default, |held| Arc::clone(&held.rows))
    };
    Some(Arc::new(DiagnosticsDrawerChrome {
        drawer: drawer.clone_without_rows(),
        rows,
    }))
}

/// The quickfix drawer `drawer` leaves on top of `current`, by the diagnostics drawer's rule.
pub(super) fn stage_quickfix_drawer(
    current: Option<&Arc<QuickfixDrawerChrome>>,
    drawer: &GuiQuickfixDrawer,
) -> Option<Arc<QuickfixDrawerChrome>> {
    let rows = if drawer.replace_rows != 0 {
        Arc::new(drawer.rows.clone())
    } else {
        current
            .filter(|held| held.drawer.offer == drawer.offer)
            .map_or_else(Arc::default, |held| Arc::clone(&held.rows))
    };
    Some(Arc::new(QuickfixDrawerChrome {
        drawer: drawer.clone_without_rows(),
        rows,
    }))
}

/// A drawer command's fields without its rows, so holding the command does not copy the rows twice.
trait CloneWithoutRows {
    fn clone_without_rows(&self) -> Self;
}

impl CloneWithoutRows for GuiDiagnosticsDrawer {
    fn clone_without_rows(&self) -> Self {
        GuiDiagnosticsDrawer {
            offer: self.offer,
            focused: self.focused,
            selected_id: self.selected_id,
            title: self.title.clone(),
            hints: self.hints.clone(),
            empty: self.empty.clone(),
            replace_rows: self.replace_rows,
            rows: Vec::new(),
        }
    }
}

impl CloneWithoutRows for GuiQuickfixDrawer {
    fn clone_without_rows(&self) -> Self {
        GuiQuickfixDrawer {
            offer: self.offer,
            focused: self.focused,
            selected_id: self.selected_id,
            current_id: self.current_id,
            title: self.title.clone(),
            hints: self.hints.clone(),
            replace_rows: self.replace_rows,
            rows: Vec::new(),
        }
    }
}
