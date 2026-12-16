//! The list drawers a frame leaves: diagnostics (`gui_diagnostics_drawer`, 0xB3), quickfix (`gui_quickfix_drawer`, 0xB5) and output (`gui_output_drawer`, 0xB4).
//!
//! Each drawer sends its rows once per offer and then only what changed, so a command with `replace_rows` 0 is applied to the drawer the chrome already holds, including one an earlier command in the same frame left. Diagnostics and quickfix keep their rows when the offer matches and ignore the command when it does not. The output drawer's rows are kept by [`super::OutputDrawer`], which the GTK frontend reads too; only its refusal lives here. These are the rules Swift's retired drawer states kept, and the frames refused here are the ones Swift's retired decoders refused.

use std::sync::Arc;

use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{
    DiagnosticsDrawerRow, GuiDiagnosticsDrawer, GuiOutputDrawer, GuiQuickfixDrawer,
    QuickfixDrawerRow,
};

const REFUSED: FrameRejectionReason = FrameRejectionReason::DecodeFailure;

/// The largest diagnostics severity: `4`, hint. `1` is an error.
const MAX_DIAGNOSTIC_SEVERITY: u8 = 4;
/// The number of output message levels (`0` debug to `3` error).
const OUTPUT_LEVELS: u8 = 4;
/// The number of output message subsystems.
const OUTPUT_SUBSYSTEMS: u8 = 8;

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

/// Refuses a diagnostics drawer the protocol does not name (`docs/GUI_PROTOCOL.md`, 0xB3): `replace_rows` other than 0 or 1, rows on a metadata update, row ids that do not ascend, or a severity outside 1 to 4.
pub(super) fn check_diagnostics_drawer(
    drawer: &GuiDiagnosticsDrawer,
) -> Result<(), FrameRejectionReason> {
    check_replace(drawer.replace_rows, drawer.rows.is_empty())?;
    let mut previous = 0;
    for row in &drawer.rows {
        if row.id <= previous || !(1..=MAX_DIAGNOSTIC_SEVERITY).contains(&row.severity) {
            return Err(REFUSED);
        }
        previous = row.id;
    }
    Ok(())
}

/// Refuses a quickfix drawer the protocol does not name (`docs/GUI_PROTOCOL.md`, 0xB5): `replace_rows` other than 0 or 1, or rows on a metadata update.
pub(super) fn check_quickfix_drawer(
    drawer: &GuiQuickfixDrawer,
) -> Result<(), FrameRejectionReason> {
    check_replace(drawer.replace_rows, drawer.rows.is_empty())
}

/// Refuses an output drawer the protocol does not name (`docs/GUI_PROTOCOL.md`, 0xB4): a flag other than 0 or 1, an anchor while following, a hidden drawer with rows or a scroll position, and rows whose ids do not ascend from `first_retained_id` or whose level, subsystem or source flag is unknown. An anchor below `first_retained_id` is not refused: its row has disappeared, and the protocol has the viewport clamp to the next matching row.
pub(super) fn check_output_drawer(drawer: &GuiOutputDrawer) -> Result<(), FrameRejectionReason> {
    let flags = [
        drawer.focused,
        drawer.follow,
        drawer.replace_rows,
        drawer.filters_changed,
    ];
    let anchor = drawer.anchor_id == 0 || drawer.follow == 0;
    let hidden_empty = drawer.offer != 0
        || (drawer.rows.is_empty()
            && drawer.anchor_id == 0
            && drawer.resume_generation == 0
            && drawer.scroll_sequence == 0);
    if flags.iter().any(|flag| *flag > 1) || !anchor || !hidden_empty {
        return Err(REFUSED);
    }
    let mut previous = 0;
    for row in &drawer.rows {
        let named = row.id > previous
            && row.id >= drawer.first_retained_id
            && row.level < OUTPUT_LEVELS
            && row.subsystem < OUTPUT_SUBSYSTEMS
            && row.has_source <= 1;
        if !named {
            return Err(REFUSED);
        }
        previous = row.id;
    }
    Ok(())
}

fn check_replace(replace_rows: u8, no_rows: bool) -> Result<(), FrameRejectionReason> {
    if replace_rows > 1 || (replace_rows == 0 && !no_rows) {
        Err(REFUSED)
    } else {
        Ok(())
    }
}

/// The diagnostics drawer `drawer` leaves on top of `current`: a replacement installs its rows; a metadata update of the held offer keeps the held rows, and one of another offer is ignored. No drawer held is the hidden drawer, offer 0 with no rows.
pub(super) fn stage_diagnostics_drawer(
    current: Option<&Arc<DiagnosticsDrawerChrome>>,
    drawer: &GuiDiagnosticsDrawer,
) -> Option<Arc<DiagnosticsDrawerChrome>> {
    let rows = if drawer.replace_rows != 0 {
        Arc::new(drawer.rows.clone())
    } else {
        let held_offer = current.map_or(0, |held| held.drawer.offer);
        if drawer.offer != held_offer {
            return current.cloned();
        }
        current.map_or_else(Arc::default, |held| Arc::clone(&held.rows))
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
        let held_offer = current.map_or(0, |held| held.drawer.offer);
        if drawer.offer != held_offer {
            return current.cloned();
        }
        current.map_or_else(Arc::default, |held| Arc::clone(&held.rows))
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
