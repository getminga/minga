use std::sync::Arc;

use imbl::Vector;
use minga_wire::generated::enums::{FrameRejectionReason, InstallOutputAction, InstallStage};
use minga_wire::generated::messages::{GuiInstallOutputDrawer, InstallOutputLine};

/// The most lines one packet carries and the BEAM retains for a run (docs/GUI_PROTOCOL.md 0xBA).
const MAX_LINES: usize = 10_000;
/// The most hints a drawer has: one close and one retry.
const MAX_HINTS: usize = 2;

/// One Show output run and its committed installer lines in ascending, consecutive id order.
#[derive(Debug)]
pub struct InstallOutputDrawer {
    /// The latest drawer command's header, with `lines` always empty.
    pub presentation: GuiInstallOutputDrawer,
    pub lines: Vector<Arc<InstallOutputLine>>,
    /// Renewed whenever a command replaces, prunes or appends a line, so a reader can tell the very lines it read from changed ones.
    lines_identity: Arc<()>,
}

impl InstallOutputDrawer {
    /// The next committed drawer, or the reason the frame is rejected (docs/GUI_PROTOCOL.md 0xBA). A replacement
    /// installs its lines; an append for the shown offer drops the lines below `first_retained_id` and adds its own,
    /// which must start one past the newest kept line, or at `first_retained_id` when none is kept. An append for
    /// another offer, or one that does not continue the lines, is malformed.
    pub(super) fn stage(
        previous: Option<&Self>,
        update: &GuiInstallOutputDrawer,
    ) -> Result<Option<Self>, FrameRejectionReason> {
        check(update)?;
        if update.offer == 0 {
            return Ok(None);
        }
        let (lines, lines_identity) = if update.replace_lines != 0 {
            (
                update.lines.iter().cloned().map(Arc::new).collect(),
                Arc::new(()),
            )
        } else {
            let previous = previous
                .filter(|drawer| drawer.presentation.offer == update.offer)
                .ok_or(FrameRejectionReason::DecodeFailure)?;
            previous.append(update)?
        };
        Ok(Some(Self {
            presentation: GuiInstallOutputDrawer {
                lines: Vec::new(),
                ..update.clone()
            },
            lines,
            lines_identity,
        }))
    }

    /// The lines `update` leaves and their identity, which is this drawer's own when it neither pruned nor appended a line.
    fn append(
        &self,
        update: &GuiInstallOutputDrawer,
    ) -> Result<(Vector<Arc<InstallOutputLine>>, Arc<()>), FrameRejectionReason> {
        let dropped = self
            .lines
            .iter()
            .take_while(|line| line.id < update.first_retained_id)
            .count();
        if dropped == 0 && update.lines.is_empty() {
            return Ok((self.lines.clone(), self.lines_identity.clone()));
        }
        let mut lines = self.lines.skip(dropped);
        let expected = lines
            .last()
            .map_or(update.first_retained_id, |line| line.id.wrapping_add(1));
        if let Some(first) = update.lines.first()
            && first.id != expected
        {
            return Err(FrameRejectionReason::DecodeFailure);
        }
        lines.extend(update.lines.iter().cloned().map(Arc::new));
        Ok((lines, Arc::new(())))
    }

    /// Whether `self` and `other` hold the very lines: no command between them replaced, pruned or appended a line.
    pub fn same_lines(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.lines_identity, &other.lines_identity)
    }

    /// The index of the line with this id, if the drawer holds it.
    pub fn line_index(&self, id: u32) -> Option<usize> {
        let index = self.lines.binary_search_by_key(&id, |line| line.id).ok()?;
        Some(index)
    }
}

/// What one packet can be checked for on its own: flags are 0 or 1, the hidden drawer is empty, a drawer has at most one
/// close and one retry hint, a line is marked only while the stage is failed, and the lines are consecutive ids that
/// start at `first_retained_id` in a replacement.
fn check(update: &GuiInstallOutputDrawer) -> Result<(), FrameRejectionReason> {
    let flags = update.focused <= 1 && update.follow <= 1 && update.replace_lines <= 1;
    if !flags || update.lines.len() > MAX_LINES {
        return Err(FrameRejectionReason::DecodeFailure);
    }
    if update.offer == 0 {
        let hidden = GuiInstallOutputDrawer {
            replace_lines: 1,
            ..GuiInstallOutputDrawer::default()
        };
        return if *update == hidden {
            Ok(())
        } else {
            Err(FrameRejectionReason::DecodeFailure)
        };
    }
    let count = |action| {
        update
            .hints
            .iter()
            .filter(|hint| hint.action == action)
            .count()
    };
    let hints = update.hints.len() <= MAX_HINTS
        && count(InstallOutputAction::Select) == 0
        && count(InstallOutputAction::Close) <= 1
        && count(InstallOutputAction::Retry) <= 1;
    let marked = update.marked_id == 0 || update.stage == InstallStage::Failed;
    let consecutive = update
        .lines
        .windows(2)
        .all(|pair| pair[0].id != u32::MAX && pair[1].id == pair[0].id + 1);
    let starts = update.lines.first().is_none_or(|first| {
        first.id >= update.first_retained_id
            && (update.replace_lines == 0 || first.id == update.first_retained_id)
    });
    if hints && marked && consecutive && starts && update.first_retained_id > 0 {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}
