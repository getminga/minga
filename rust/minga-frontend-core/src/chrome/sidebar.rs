//! The sidebar chrome a frame leaves: the file tree (`gui_file_tree`, 0x93) with its selection (`gui_file_tree_selection`, 0x94), git status (`gui_git_status`, 0x85), the sidebar host (`gui_sidebars`, 0x9F) and the Observatory (`gui_observatory`, 0x9A).
//!
//! Each is kept as the BEAM sent it, so the shell reads it from the committed snapshot instead of decoding it again. A file tree selection merges into the tree of its generation, the rule `docs/GUI_PROTOCOL.md` (0x94) gives a frontend. The frames refused here are a file tree whose empty list does not describe an empty folder, an Observatory whose header miscounts its nodes, and an identifier the BEAM makes that is not UTF-8: the sidebar ids, the Observatory pids and the file tree's close hint id. Filesystem paths (the file tree's root, selected ids, row ids, paths and relative paths, and git status's entry paths and base path) are held as sent even when they are not UTF-8, because the BEAM sends the bytes the filesystem holds and a refused frame is resent as a keyframe that would be refused again. Display text is held as sent too, and the shell shows each invalid byte as U+FFFD.

use std::collections::HashMap;
use std::sync::Arc;

use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::GuiGitStatus;
use minga_wire::hand::gui_file_tree::{GuiFileTree, TreeState};
use minga_wire::hand::gui_file_tree_selection::GuiFileTreeSelection;
use minga_wire::hand::gui_observatory::GuiObservatory;
use minga_wire::hand::gui_sidebars::GuiSidebars;

use super::is_utf8;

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

/// Refuses a file tree whose empty list does not describe an empty folder (`docs/GUI_PROTOCOL.md`, 0x93), since only an empty tree with no rows carries one, or whose close hint `id` is not UTF-8.
///
/// The close hint id is an identifier the BEAM makes (`tree_close:N`) and the shell sends back to it, so one that is not UTF-8 is malformed. The tree's `selected_id` and `root` and each row's `id`, `path` and `rel_path` are filesystem paths, which the BEAM sends as the bytes the filesystem holds (the golden `gui_file_tree.ready_invalid_utf8`), so they are held as sent even when they are not UTF-8: refusing them would refuse every keyframe the BEAM resends after the rejection, and the editor would stop updating. Each row's `name`, `icon` and `editing_text`, the `error_reason` and the close hint's `key` and `label` are display text, also held as sent.
pub(super) fn check_file_tree(tree: &GuiFileTree) -> Result<(), FrameRejectionReason> {
    let empty_folder_only =
        tree.empty_list.is_none() || (tree.tree_state == TreeState::Empty && tree.rows.is_empty());
    let close_hint = tree
        .close_hint
        .as_ref()
        .is_none_or(|hint| is_utf8(&hint.id));
    if empty_folder_only && close_hint {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

/// Refuses a sidebar host whose `active_id` or any sidebar's `id` is not UTF-8: the shell keys each sidebar by its id as its SwiftUI identity and picks the active sidebar by matching the active id against them, so a lossy decode could merge two sidebars or show the wrong one. The BEAM's sidebar registry (`MingaEditor.Extension.Sidebar`) refuses an id that is not valid UTF-8 at registration, and the active id is always one of the registered ids, so this refusal only guards against a BEAM bug. A sidebar's `display_name` and `icon` are display text, held as sent even when they are not UTF-8, and its `semantic_kind` is held as sent too, since a kind the shell cannot read falls back to the generic sidebar.
pub(super) fn check_sidebars(sidebars: &GuiSidebars) -> Result<(), FrameRejectionReason> {
    if is_utf8(&sidebars.active_id) && sidebars.sidebars.iter().all(|sidebar| is_utf8(&sidebar.id))
    {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

/// Refuses an Observatory whose header counts a different number of nodes than it sends (`docs/GUI_PROTOCOL.md`, 0x9A), where a payload without a header counts none, or a node whose `pid` or `parent_pid` is not UTF-8. The shell keys each process row by its pid, sends a pid back to the BEAM to inspect that process, and builds the process tree by matching each parent pid against them, so a lossy decode would inspect, merge or reparent the wrong process. A node's `name` is display text, held as sent even when it is not UTF-8. A sparkline's pid never reaches the shell: the core pairs it with its node by bytes.
pub(super) fn check_observatory(observatory: &GuiObservatory) -> Result<(), FrameRejectionReason> {
    let counted = observatory
        .header
        .map_or(0, |header| usize::from(header.node_count));
    let identities = observatory
        .nodes
        .iter()
        .all(|node| is_utf8(&node.pid) && is_utf8(&node.parent_pid));
    if counted == observatory.nodes.len() && identities {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}
