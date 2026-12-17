use std::sync::Arc;

use imbl::Vector;
use minga_wire::generated::messages::{GuiInstallOutputDrawer, InstallOutputLine};

/// One Show output run and its committed installer lines in ascending id order.
#[derive(Debug)]
pub struct InstallOutputDrawer {
    /// The latest drawer command's metadata, with `lines` always empty.
    pub presentation: GuiInstallOutputDrawer,
    pub lines: Vector<Arc<InstallOutputLine>>,
}

impl InstallOutputDrawer {
    /// The next committed drawer. A metadata-only update keeps the lines of the same offer: a sent line whose id
    /// the drawer holds replaces it (the newest line can still be growing) and the rest append. An update for an
    /// offer the drawer does not hold without `replace_lines` keeps nothing, because the frontend has lost its base.
    pub(super) fn stage(previous: Option<&Self>, update: &GuiInstallOutputDrawer) -> Option<Self> {
        if update.offer == 0 {
            return None;
        }
        let lines = if update.replace_lines != 0 {
            update.lines.iter().cloned().map(Arc::new).collect()
        } else {
            let previous = previous.filter(|drawer| drawer.presentation.offer == update.offer)?;
            previous.merge(&update.lines)
        };
        Some(Self {
            presentation: GuiInstallOutputDrawer {
                lines: Vec::new(),
                ..update.clone()
            },
            lines,
        })
    }

    fn merge(&self, newer: &[InstallOutputLine]) -> Vector<Arc<InstallOutputLine>> {
        let Some(first) = newer.first() else {
            return self.lines.clone();
        };
        let keep = self
            .lines
            .iter()
            .take_while(|line| line.id < first.id)
            .count();
        let mut lines = self.lines.clone();
        lines.truncate(keep);
        lines.extend(newer.iter().cloned().map(Arc::new));
        lines
    }

    /// The index of the line with this id, if the drawer holds it.
    pub fn line_index(&self, id: u32) -> Option<usize> {
        let index = self.lines.binary_search_by_key(&id, |line| line.id).ok()?;
        Some(index)
    }
}
