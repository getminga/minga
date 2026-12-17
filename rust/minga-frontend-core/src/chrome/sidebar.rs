//! The sidebar chrome a frame leaves: the file tree (`gui_file_tree`, 0x93) with its selection (`gui_file_tree_selection`, 0x94), git status (`gui_git_status`, 0x85), the sidebar host (`gui_sidebars`, 0x9F) and the Observatory (`gui_observatory`, 0x9A).
//!
//! Each is kept as the BEAM sent it, so the shell reads it from the committed snapshot instead of decoding it again. A file tree selection merges into the tree of its generation, the rule `docs/GUI_PROTOCOL.md` (0x94) gives a frontend. The frames refused here are the ones Swift's retired decoders refused.

use std::collections::HashMap;
use std::sync::Arc;

use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::GuiGitStatus;
use minga_wire::hand::gui_file_tree::{GuiFileTree, TreeState};
use minga_wire::hand::gui_file_tree_selection::GuiFileTreeSelection;
use minga_wire::hand::gui_observatory::GuiObservatory;

/// `gui_file_tree` tree flag bit 1: the tree has keyboard focus.
const TREE_FOCUSED: u8 = 0x02;
/// `gui_file_tree_selection` flag bit 0: the tree has keyboard focus.
const SELECTION_FOCUSED: u8 = 0x01;
/// The largest `gui_git_status` entry section the frontend draws: `3`, conflicted.
const MAX_GIT_SECTION: u8 = 3;

/// The committed file tree: the last `gui_file_tree` command, hidden or not, with the selections merged into it since.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FileTreeChrome {
    /// The command as sent. Its `Arc` is the command's identity: a selection merged since shares it, a new command replaces it. Its rows' selected and focused bits are as sent.
    pub tree: Arc<GuiFileTree>,
    /// The selected row id: the command's, replaced by a merged selection that names a row the tree holds.
    pub selected_id: Vec<u8>,
    /// Whether the tree has keyboard focus: the command's tree flag, replaced by a merged selection's.
    pub focused: bool,
}

impl FileTreeChrome {
    pub(super) fn new(tree: &GuiFileTree) -> FileTreeChrome {
        FileTreeChrome {
            selected_id: tree.selected_id.clone(),
            focused: tree.tree_flags & TREE_FOCUSED != 0,
            tree: Arc::new(tree.clone()),
        }
    }

    /// Whether the tree shows, which is every state but hidden.
    pub fn visible(&self) -> bool {
        self.tree.tree_state != TreeState::Hidden
    }

    /// The tree with `selection` merged, or `None` when the selection does not land on it: the tree is hidden or of another generation. A selection of the same generation always moves focus, and moves the selected row only to a row the tree holds.
    pub(super) fn merging(&self, selection: &GuiFileTreeSelection) -> Option<FileTreeChrome> {
        if !self.visible() || self.tree.generation != selection.generation {
            return None;
        }
        let holds = self
            .tree
            .rows
            .iter()
            .any(|row| row.id == selection.selected_id);
        Some(FileTreeChrome {
            tree: Arc::clone(&self.tree),
            selected_id: if holds {
                selection.selected_id.clone()
            } else {
                self.selected_id.clone()
            },
            focused: selection.flags & SELECTION_FOCUSED != 0,
        })
    }
}

/// The committed git status: the last `gui_git_status` command, shown or hidden by its `panel_id` (0 hides the panel, while its toast and syncing state still apply).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GitStatusChrome {
    /// The command as sent, less the entries whose section the frontend does not draw.
    pub status: GuiGitStatus,
    /// What the frontend logs as a warning for this command: one line per entry dropped for an unknown section.
    pub warnings: Vec<String>,
}

impl GitStatusChrome {
    /// Keeps `status`, dropping an entry of a section the frontend does not draw with a warning, as the shell did. A hidden panel draws no entries, so it warns about none.
    pub(super) fn new(status: &GuiGitStatus) -> GitStatusChrome {
        let mut warnings = Vec::new();
        let mut status = status.clone();
        if status.panel_id != 0 {
            status.entries.retain(|entry| {
                let known = entry.section <= MAX_GIT_SECTION;
                if !known {
                    warnings.push(format!("Invalid git status section: {}", entry.section));
                }
                known
            });
        }
        GitStatusChrome { status, warnings }
    }

    /// Whether the panel shows: a `panel_id` of 0 hides it.
    pub fn visible(&self) -> bool {
        self.status.panel_id != 0
    }
}

/// The visible Observatory, each node paired with its sparkline.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ObservatoryChrome {
    /// The command as sent.
    pub observatory: GuiObservatory,
    /// For each node, the index in `observatory.sparklines` of the last sparkline sent for its pid, or `None` when none was.
    pub node_sparklines: Vec<Option<usize>>,
}

impl ObservatoryChrome {
    /// The visible Observatory `observatory` leaves, or `None` when it hides it.
    pub(super) fn new(observatory: &GuiObservatory) -> Option<ObservatoryChrome> {
        if observatory.header.is_none_or(|header| header.visible == 0) {
            return None;
        }
        let mut last: HashMap<&[u8], usize> = HashMap::with_capacity(observatory.sparklines.len());
        for (index, sparkline) in observatory.sparklines.iter().enumerate() {
            last.insert(sparkline.pid.as_slice(), index);
        }
        let node_sparklines = observatory
            .nodes
            .iter()
            .map(|node| last.get(node.pid.as_slice()).copied())
            .collect();
        Some(ObservatoryChrome {
            observatory: observatory.clone(),
            node_sparklines,
        })
    }

    /// The samples of node `index`'s sparkline, empty when it has none.
    pub fn samples(&self, index: usize) -> &[u16] {
        self.node_sparklines
            .get(index)
            .copied()
            .flatten()
            .and_then(|sparkline| self.observatory.sparklines.get(sparkline))
            .map_or(&[], |sparkline| sparkline.samples.as_slice())
    }
}

/// Refuses a file tree whose empty list does not describe an empty folder (`docs/GUI_PROTOCOL.md`, 0x93): only an empty tree with no rows carries one.
pub(super) fn check_file_tree(tree: &GuiFileTree) -> Result<(), FrameRejectionReason> {
    if tree.empty_list.is_some() && (tree.tree_state != TreeState::Empty || !tree.rows.is_empty()) {
        Err(FrameRejectionReason::DecodeFailure)
    } else {
        Ok(())
    }
}

/// Refuses a git status whose paths are not UTF-8: the entry base path and each entry's path. The shell sends an entry's path back to the BEAM in its actions and opens the base path joined with it in Finder, so a lossy decode would name another file. The branch, the last commit message and the toast message are display text and are held as sent even when they are not UTF-8; the protocol's UTF-8 rule (`docs/PROTOCOL.md`) binds the sender, and the shell shows each invalid byte as U+FFFD. Every other value is accepted: a `syncing` byte above 1 reads as syncing, a toast `present` byte other than 1 carries no toast (the schema reads the toast's fields only when it is 1), and a panel id without a commit target, or the reverse, is shown as sent; the BEAM validates the ids an action echoes. An entry's section and status, and the toast's level and action, are not refused here.
pub(super) fn check_git_status(status: &GuiGitStatus) -> Result<(), FrameRejectionReason> {
    let utf8 = |text: &[u8]| std::str::from_utf8(text).is_ok();
    let paths =
        utf8(&status.entry_base_path) && status.entries.iter().all(|entry| utf8(&entry.path));
    if paths {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

/// Refuses an Observatory whose header counts a different number of nodes than it sends (`docs/GUI_PROTOCOL.md`, 0x9A). A payload without a header counts none.
pub(super) fn check_observatory(observatory: &GuiObservatory) -> Result<(), FrameRejectionReason> {
    let counted = observatory
        .header
        .map_or(0, |header| usize::from(header.node_count));
    if counted == observatory.nodes.len() {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}
