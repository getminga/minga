//! The agent-workflow surfaces of a [`MingaChromeSnapshot`]: the tasks drawer (`gui_tasks_drawer`, 0xAC), task review (`gui_task_review`, 0xB3), the agent queue (`gui_agent_queue`, 0xAD), agent help (`gui_agent_help`, 0xAB) the surface layout (`gui_surface_layout`, 0xA4) and the subagent peek's metadata (`gui_subagent_peek`, 0xAF).
//!
//! Each surface has a header accessor that writes its scalars and child counts, indexed child accessors for its rows, and a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once. Task review also has [`minga_chrome_snapshot_same_task_review_nodes`], which says whether two snapshots hold the nodes of the very same command, so the shell rebuilds its node index only when a frame sent new nodes. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use minga_frontend_core::Chrome;
use minga_wire::generated::messages::{
    AgentQueueRow, EmptyList, GuiAgentQueue, TasksDrawerHint, TasksDrawerLine,
};
use minga_wire::hand::gui_agent_help::{GuiAgentHelp, HelpGroup};

use super::overlays::{NO_BYTES, bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot, MingaEmptyList, MingaEmptyListAction, MingaRect};

impl Default for MingaBytes {
    fn default() -> Self {
        NO_BYTES
    }
}

/// The open tasks drawer. `focused` is the wire byte; `view` is 0 the list, 1 a request's diff, 2 a task's output. Its counts, hints, rows and view lines are read by index; its empty state, when `has_empty`, with [`minga_chrome_snapshot_tasks_drawer_empty`].
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTasksDrawer {
    pub focused: u8,
    pub name: MingaBytes,
    pub title: MingaBytes,
    pub note: MingaBytes,
    pub count_count: usize,
    pub hint_count: usize,
    pub row_count: usize,
    pub view: u8,
    pub view_title: MingaBytes,
    pub view_line_count: usize,
    pub view_offset: u16,
    pub prompt: MingaBytes,
    pub has_empty: bool,
    pub key_offer: u64,
}

/// How many tasks are in one state; `state` is the design-token state byte.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTasksDrawerCount {
    pub state: u8,
    pub count: u16,
}

/// A key and what it does.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTasksDrawerHint {
    pub key: MingaBytes,
    pub label: MingaBytes,
}

/// One task or subagent row. `flags` bit 0 is the last child, bit 1 the selection; `state` is the design-token state byte. Its detail lines and actions are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTasksDrawerRow {
    pub id: MingaBytes,
    pub depth: u8,
    pub flags: u8,
    pub state: u8,
    pub title: MingaBytes,
    pub words: MingaBytes,
    pub age: MingaBytes,
    pub detail_count: usize,
    pub action_count: usize,
    pub approval_offer: u64,
}

/// One line of a row's detail or of the drawer's view, with its number in the file a diff changes (0 for none).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTasksDrawerLine {
    pub text: MingaBytes,
    pub number: u32,
}

/// The open agent queue. `focused` is the wire byte; `selected_id` is 0 for no selection. Its hints and rows are read by index; its empty state, which is empty when its title is, with [`minga_chrome_snapshot_agent_queue_empty`].
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentQueue {
    pub focused: u8,
    pub workspace_id: u32,
    pub record_id: MingaBytes,
    pub title: MingaBytes,
    pub summary: MingaBytes,
    pub removed_note: MingaBytes,
    pub selected_id: u64,
    pub hint_count: usize,
    pub pending_count: usize,
    pub removed_count: usize,
}

/// A key the queue offers; `action` is its `agent_queue_action` wire byte.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentQueueHint {
    pub action: u8,
    pub key: MingaBytes,
    pub label: MingaBytes,
}

/// One queued message. `kind` is 0 steering, 1 follow-up; `send_now` is the wire byte. Its attachment labels are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentQueueRow {
    pub id: u64,
    pub revision: u64,
    pub kind: u8,
    pub label: MingaBytes,
    pub preview: MingaBytes,
    pub attachment_count: u16,
    pub more_lines: u16,
    pub send_now: u8,
    pub attachment_label_count: usize,
}

/// One titled group of agent help bindings.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentHelpGroup {
    pub title: MingaBytes,
    pub binding_count: usize,
}

/// One key and what it does.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentHelpBinding {
    pub key: MingaBytes,
    pub description: MingaBytes,
}

/// Where one surface sits, in cells.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSurfacePlacement {
    pub surface_id: u16,
    pub row: u16,
    pub col: u16,
    pub width: u16,
    pub height: u16,
    pub z: u16,
    pub hit_kind: u8,
}

/// The open task review: its metadata, and the counts of its closed groups and nodes. `selected_line` is `u32::MAX` for no selection. Metadata updates merged since the nodes' command are included.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTaskReview {
    pub window_id: u16,
    pub generation: u64,
    pub offer: u64,
    pub selected_line: u32,
    pub closed_group_count: usize,
    pub node_count: usize,
}

/// One review node. `kind` is its `task_review_node_kind` wire byte; `flags` bit 0 says it expands, bit 1 that it is a new file. Its fields are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTaskReviewNode {
    pub id: MingaBytes,
    pub parent_id: MingaBytes,
    pub kind: u8,
    pub line: u32,
    pub flags: u8,
    pub field_count: usize,
}

/// One field of a review node, over UTF-8 bytes `first_byte..last_byte` of its line. `role` is its `task_review_field_role` wire byte.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTaskReviewField {
    pub role: u8,
    pub state: u8,
    pub action: u8,
    pub first_byte: u32,
    pub last_byte: u32,
    pub text: MingaBytes,
}

pub(super) fn hint(h: &TasksDrawerHint) -> MingaTasksDrawerHint {
    MingaTasksDrawerHint {
        key: bytes(&h.key),
        label: bytes(&h.label),
    }
}

fn line(l: &TasksDrawerLine) -> MingaTasksDrawerLine {
    MingaTasksDrawerLine {
        text: bytes(&l.text),
        number: l.number,
    }
}

pub(super) fn empty_list(e: &EmptyList) -> MingaEmptyList {
    MingaEmptyList {
        glyph: bytes(&e.glyph),
        title: bytes(&e.title),
        why: bytes(&e.why),
        selected: e.selected,
        action_count: e.actions.len(),
    }
}

pub(super) fn empty_action(e: &EmptyList, index: usize) -> Option<MingaEmptyListAction> {
    let action = e.actions.get(index)?;
    Some(MingaEmptyListAction {
        id: bytes(&action.id),
        key: bytes(&action.key),
        label: bytes(&action.label),
    })
}

fn queue_rows(queue: &GuiAgentQueue, removed: bool) -> &[AgentQueueRow] {
    if removed {
        &queue.removed
    } else {
        &queue.pending
    }
}

fn help_groups(chrome: &Chrome) -> Option<&[HelpGroup]> {
    match chrome.agent_help()? {
        GuiAgentHelp::Visible(groups) => Some(groups),
        GuiAgentHelp::Hidden => None,
    }
}

// --- Tasks drawer ---

/// Writes the open tasks drawer. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_tasks_drawer(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaTasksDrawer,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let d = c.tasks_drawer()?;
            Some(MingaTasksDrawer {
                focused: d.focused,
                name: bytes(&d.name),
                title: bytes(&d.title),
                note: bytes(&d.note),
                count_count: d.counts.len(),
                hint_count: d.hints.len(),
                row_count: d.rows.len(),
                view: d.view,
                view_title: bytes(&d.view_title),
                view_line_count: d.view_lines.len(),
                view_offset: d.view_offset,
                prompt: bytes(&d.prompt),
                has_empty: d.has_empty != 0,
                key_offer: d.key_offer,
            })
        })
    }
}

/// Writes state count `index`. Returns false when there is no such count.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_tasks_drawer_count(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaTasksDrawerCount,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let count = c.tasks_drawer()?.counts.get(index)?;
            Some(MingaTasksDrawerCount {
                state: count.state,
                count: count.count,
            })
        })
    }
}

/// Writes drawer hint `index`. Returns false when there is no such hint.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_tasks_drawer_hint(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaTasksDrawerHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.tasks_drawer()?.hints.get(index).map(hint)
        })
    }
}

/// Writes row `index`. Returns false when there is no such row.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_tasks_drawer_row(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaTasksDrawerRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let row = c.tasks_drawer()?.rows.get(index)?;
            Some(MingaTasksDrawerRow {
                id: bytes(&row.id),
                depth: row.depth,
                flags: row.flags,
                state: row.state,
                title: bytes(&row.title),
                words: bytes(&row.words),
                age: bytes(&row.age),
                detail_count: row.detail.len(),
                action_count: row.actions.len(),
                approval_offer: row.approval_offer,
            })
        })
    }
}

/// Writes detail line `index` of row `row`. Returns false when there is no such line.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_tasks_drawer_row_detail(
    snapshot: *const MingaChromeSnapshot,
    row: usize,
    index: usize,
    out: *mut MingaTasksDrawerLine,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.tasks_drawer()?.rows.get(row)?.detail.get(index).map(line)
        })
    }
}

/// Writes action `index` of row `row`. Returns false when there is no such action.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_tasks_drawer_row_action(
    snapshot: *const MingaChromeSnapshot,
    row: usize,
    index: usize,
    out: *mut MingaTasksDrawerHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.tasks_drawer()?
                .rows
                .get(row)?
                .actions
                .get(index)
                .map(hint)
        })
    }
}

/// Writes view line `index`. Returns false when there is no such line.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_tasks_drawer_view_line(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaTasksDrawerLine,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.tasks_drawer()?.view_lines.get(index).map(line)
        })
    }
}

/// Writes the drawer's empty state. Returns false when the drawer is hidden or has none.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_tasks_drawer_empty(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaEmptyList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let d = c.tasks_drawer()?;
            (d.has_empty != 0).then(|| empty_list(&d.empty))
        })
    }
}

/// Writes empty-state action `index`. Returns false when there is no such action.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_tasks_drawer_empty_action(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEmptyListAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let d = c.tasks_drawer()?;
            if d.has_empty == 0 {
                return None;
            }
            empty_action(&d.empty, index)
        })
    }
}

/// Whether both hold the very tasks drawer one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_tasks_drawer(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_tasks_drawer_command) }
}

// --- Agent queue ---

/// Writes the open agent queue. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_queue(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaAgentQueue,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let q = c.agent_queue()?;
            Some(MingaAgentQueue {
                focused: q.focused,
                workspace_id: q.workspace_id,
                record_id: bytes(&q.record_id),
                title: bytes(&q.title),
                summary: bytes(&q.summary),
                removed_note: bytes(&q.removed_note),
                selected_id: q.selected_id,
                hint_count: q.hints.len(),
                pending_count: q.pending.len(),
                removed_count: q.removed.len(),
            })
        })
    }
}

/// Writes queue hint `index`. Returns false when there is no such hint.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_queue_hint(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaAgentQueueHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let h = c.agent_queue()?.hints.get(index)?;
            Some(MingaAgentQueueHint {
                action: h.action.to_wire(),
                key: bytes(&h.key),
                label: bytes(&h.label),
            })
        })
    }
}

/// Writes row `index` of the removed rows when `removed`, else of the pending ones. Returns false when there is no such row.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_queue_row(
    snapshot: *const MingaChromeSnapshot,
    removed: bool,
    index: usize,
    out: *mut MingaAgentQueueRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let row = queue_rows(c.agent_queue()?, removed).get(index)?;
            Some(MingaAgentQueueRow {
                id: row.id,
                revision: row.revision,
                kind: row.kind,
                label: bytes(&row.label),
                preview: bytes(&row.preview),
                attachment_count: row.attachment_count,
                more_lines: row.more_lines,
                send_now: row.send_now,
                attachment_label_count: row.attachments.len(),
            })
        })
    }
}

/// Writes attachment label `index` of the row `minga_chrome_snapshot_agent_queue_row` names. Returns false when there is no such label.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_queue_row_attachment(
    snapshot: *const MingaChromeSnapshot,
    removed: bool,
    row: usize,
    index: usize,
    out: *mut MingaBytes,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let row = queue_rows(c.agent_queue()?, removed).get(row)?;
            row.attachments.get(index).map(|a| bytes(&a.label))
        })
    }
}

/// Writes the open queue's empty state, which is empty when the queue has messages. Returns false while the queue is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_queue_empty(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaEmptyList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { read_into(snapshot, out, |c| Some(empty_list(&c.agent_queue()?.empty))) }
}

/// Writes queue empty-state action `index`. Returns false when there is no such action.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_queue_empty_action(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEmptyListAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            empty_action(&c.agent_queue()?.empty, index)
        })
    }
}

/// Whether both hold the very agent queue one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_agent_queue(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_agent_queue_command) }
}

// --- Agent help ---

/// Writes how many groups the shown agent help has. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out_group_count` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_help(
    snapshot: *const MingaChromeSnapshot,
    out_group_count: *mut usize,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out_group_count, |c| {
            help_groups(c).map(<[_]>::len)
        })
    }
}

/// Writes help group `index`. Returns false when there is no such group.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_help_group(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaAgentHelpGroup,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let group = help_groups(c)?.get(index)?;
            Some(MingaAgentHelpGroup {
                title: bytes(&group.title),
                binding_count: group.bindings.len(),
            })
        })
    }
}

/// Writes binding `index` of help group `group`. Returns false when there is no such binding.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_help_binding(
    snapshot: *const MingaChromeSnapshot,
    group: usize,
    index: usize,
    out: *mut MingaAgentHelpBinding,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let binding = help_groups(c)?.get(group)?.bindings.get(index)?;
            Some(MingaAgentHelpBinding {
                key: bytes(&binding.key),
                description: bytes(&binding.description),
            })
        })
    }
}

/// Whether both hold the very agent help one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_agent_help(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_agent_help_command) }
}

// --- Surface layout ---

/// Writes how many placements the committed surface layout has (0 when it sent no placements section). Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out_placement_count` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_surface_layout(
    snapshot: *const MingaChromeSnapshot,
    out_placement_count: *mut usize,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out_placement_count, |c| {
            Some(c.surface_layout()?.placements.as_ref().map_or(0, Vec::len))
        })
    }
}

/// Writes placement `index`, in the order the BEAM sent them. Returns false when there is no such placement.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_surface_layout_placement(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaSurfacePlacement,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let p = c.surface_layout()?.placements.as_ref()?.get(index)?;
            Some(MingaSurfacePlacement {
                surface_id: p.surface_id,
                row: p.rect.row,
                col: p.rect.col,
                width: p.rect.width,
                height: p.rect.height,
                z: p.z,
                hit_kind: p.hit_kind,
            })
        })
    }
}

/// Whether both hold the very surface layout one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_surface_layout(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_surface_layout_command) }
}

// --- Task review ---

/// Writes the open task review's metadata and counts. Returns false while no review is open.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_task_review(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaTaskReview,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let r = c.task_review()?;
            Some(MingaTaskReview {
                window_id: r.window_id,
                generation: r.generation,
                offer: r.offer,
                selected_line: r.selected_line,
                closed_group_count: r.closed_groups.len(),
                node_count: r.nodes.len(),
            })
        })
    }
}

/// Writes the line of closed group `index`. Returns false when there is no such group.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out_line` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_task_review_closed_group(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out_line: *mut u32,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out_line, |c| {
            c.task_review()?.closed_groups.get(index).map(|f| f.line)
        })
    }
}

/// Writes node `index`, in the order the BEAM sent them. Returns false when there is no such node.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_task_review_node(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaTaskReviewNode,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let node = c.task_review()?.nodes.get(index)?;
            Some(MingaTaskReviewNode {
                id: bytes(&node.id),
                parent_id: bytes(&node.parent_id),
                kind: node.kind.to_wire(),
                line: node.line,
                flags: node.flags,
                field_count: node.fields.len(),
            })
        })
    }
}

/// Writes field `index` of node `node`. Returns false when there is no such field.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_task_review_field(
    snapshot: *const MingaChromeSnapshot,
    node: usize,
    index: usize,
    out: *mut MingaTaskReviewField,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let field = c.task_review()?.nodes.get(node)?.fields.get(index)?;
            Some(MingaTaskReviewField {
                role: field.role.to_wire(),
                state: field.state,
                action: field.action,
                first_byte: field.first_byte,
                last_byte: field.last_byte,
                text: bytes(&field.text),
            })
        })
    }
}

/// Whether both hold the very task review command one frame sent, its metadata included. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_task_review(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_task_review_command) }
}

/// Whether both hold the nodes of the very same `gui_task_review` command; a metadata update merged onto them since does not count. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_task_review_nodes(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_task_review_nodes) }
}

// --- Agent chat pane target ---

/// The window a split conversation's header focuses (`gui_agent_chat` section 0x18): its window id and accessibility generation.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentPaneTarget {
    pub window_id: u16,
    pub generation: u64,
}

/// Writes the pane target of the last `gui_agent_chat` since the last keyframe. Returns false when that chat was hidden or named no target. The chat itself is the conversation snapshot's (`minga_conversation_snapshot_chat`), and this target belongs to the very command that set it, so read it when the chat changed.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_agent_pane_target(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaAgentPaneTarget,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let target = c.agent_pane_target()?;
            Some(MingaAgentPaneTarget {
                window_id: target.window_id,
                generation: target.generation,
            })
        })
    }
}

// --- Subagent peek ---

/// The committed subagent peek (`gui_subagent_peek`, 0xAF): the parent window, its started steps, read by index, and whether a pane is open, read with [`minga_chrome_snapshot_subagent_peek_pane`]. Its child transcript is the conversation snapshot's (`MINGA_TRANSCRIPT_PEEK`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSubagentPeek {
    pub parent_window_id: u16,
    pub step_count: usize,
    pub has_pane: bool,
}

/// A started step: the transcript entry it is drawn in, the child it started, its label and its report.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSubagentPeekStep {
    pub entry_id: u32,
    pub token: MingaBytes,
    pub label: MingaBytes,
    pub report: MingaBytes,
}

/// The open peek pane, the first the command sent. `state` is the design-token state byte, `flags` the byte as sent. Its siblings are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSubagentPeekPane {
    pub window_id: u16,
    pub parent_rect: MingaRect,
    pub peek_rect: MingaRect,
    pub token: MingaBytes,
    pub parent: MingaBytes,
    pub title: MingaBytes,
    pub state: u8,
    pub elapsed: MingaBytes,
    pub index: u16,
    pub sibling_count: usize,
    pub brief: MingaBytes,
    pub result: MingaBytes,
    pub prompt: MingaBytes,
    pub cursor_row: u32,
    pub cursor_column: u32,
    pub flags: u8,
    pub notice: MingaBytes,
}

/// One sibling of the open child.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSubagentPeekSibling {
    pub token: MingaBytes,
    pub title: MingaBytes,
    pub state: u8,
}

/// Writes the committed subagent peek. Returns false when none is open: no frame since the last keyframe sent one with a pane or a step.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaSubagentPeek,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let peek = c.subagent_peek()?;
            Some(MingaSubagentPeek {
                parent_window_id: peek.parent_window_id,
                step_count: peek.steps.len(),
                has_pane: !peek.panes.is_empty(),
            })
        })
    }
}

/// Writes started step `index`. Returns false when there is no such step.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_step(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaSubagentPeekStep,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let step = c.subagent_peek()?.steps.get(index)?;
            Some(MingaSubagentPeekStep {
                entry_id: step.entry_id,
                token: bytes(&step.token),
                label: bytes(&step.label),
                report: bytes(&step.report),
            })
        })
    }
}

/// Writes the open pane. Returns false when the peek has none.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_pane(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaSubagentPeekPane,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let pane = c.subagent_peek()?.panes.first()?;
            Some(MingaSubagentPeekPane {
                window_id: pane.window_id,
                parent_rect: MingaRect::from(&pane.parent_rect),
                peek_rect: MingaRect::from(&pane.peek_rect),
                token: bytes(&pane.token),
                parent: bytes(&pane.parent),
                title: bytes(&pane.title),
                state: pane.state,
                elapsed: bytes(&pane.elapsed),
                index: pane.index,
                sibling_count: pane.siblings.len(),
                brief: bytes(&pane.brief),
                result: bytes(&pane.result),
                prompt: bytes(&pane.prompt),
                cursor_row: pane.cursor_row,
                cursor_column: pane.cursor_column,
                flags: pane.flags,
                notice: bytes(&pane.notice),
            })
        })
    }
}

/// Writes sibling `index` of the open pane. Returns false when there is no such sibling.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_sibling(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaSubagentPeekSibling,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let sibling = c.subagent_peek()?.panes.first()?.siblings.get(index)?;
            Some(MingaSubagentPeekSibling {
                token: bytes(&sibling.token),
                title: bytes(&sibling.title),
                state: sibling.state,
            })
        })
    }
}

/// Whether both snapshots hold the very subagent peek one frame sent; a NULL `previous` stands for the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_subagent_peek(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_subagent_peek_command) }
}

// --- Subagent peek details (0xC4) ---

/// Committed `gui_subagent_peek_details` (0xC4) matched to the open pane by `(window_id, token)`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSubagentPeekDetails {
    pub window_id: u16,
    pub token: MingaBytes,
    pub assignment: MingaBytes,
    pub model: MingaBytes,
    pub model_source: u8,
    pub thinking_level: MingaBytes,
    pub thinking_source: u8,
    pub brief_block_count: usize,
}

/// One `brief_markdown_block` inside `gui_subagent_peek_details`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaBriefMarkdownBlock {
    pub block_id: u32,
    pub kind: u8,
    pub level: u8,
    pub flags: u8,
    pub number: u32,
    pub language: MingaBytes,
    pub code: MingaBytes,
    pub run_count: usize,
    pub line_count: usize,
    pub header_cell_count: usize,
    pub row_count: usize,
}

/// One `brief_styled_run` (`fg`/`bg` packed as `0xRRGGBB`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaBriefStyledRun {
    pub text: MingaBytes,
    pub fg: u32,
    pub bg: u32,
    pub flags: u8,
    pub url: MingaBytes,
}

/// One `brief_table_header_cell` (`alignment` is `brief_table_alignment`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaBriefTableHeaderCell {
    pub alignment: u8,
    pub run_count: usize,
}

fn ffi_brief_run(run: &minga_wire::generated::messages::BriefStyledRun) -> MingaBriefStyledRun {
    MingaBriefStyledRun {
        text: bytes(&run.text),
        fg: run.fg,
        bg: run.bg,
        flags: run.flags,
        url: bytes(&run.url),
    }
}

/// Writes the committed `gui_subagent_peek_details`. Returns false when none matches the open pane.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_details(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaSubagentPeekDetails,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let d = c.subagent_peek_details()?;
            Some(MingaSubagentPeekDetails {
                window_id: d.window_id,
                token: bytes(&d.token),
                assignment: bytes(&d.assignment),
                model: bytes(&d.model),
                model_source: d.model_source.to_wire(),
                thinking_level: bytes(&d.thinking_level),
                thinking_source: d.thinking_source.to_wire(),
                brief_block_count: d.brief_blocks.len(),
            })
        })
    }
}

/// Writes brief markdown block `index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_brief_block(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaBriefMarkdownBlock,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let b = c.subagent_peek_details()?.brief_blocks.get(index)?;
            Some(MingaBriefMarkdownBlock {
                block_id: b.block_id,
                kind: b.kind.to_wire(),
                level: b.level,
                flags: b.flags,
                number: b.number,
                language: bytes(&b.language),
                code: bytes(&b.code),
                run_count: b.runs.len(),
                line_count: b.lines.len(),
                header_cell_count: b.header_cells.len(),
                row_count: b.rows.len(),
            })
        })
    }
}

/// Writes direct run `run_index` of brief block `block_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_brief_run(
    snapshot: *const MingaChromeSnapshot,
    block_index: usize,
    run_index: usize,
    out: *mut MingaBriefStyledRun,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let run = c
                .subagent_peek_details()?
                .brief_blocks
                .get(block_index)?
                .runs
                .get(run_index)?;
            Some(ffi_brief_run(run))
        })
    }
}

/// Writes the run count of line `line_index` of brief block `block_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_brief_line_len(
    snapshot: *const MingaChromeSnapshot,
    block_index: usize,
    line_index: usize,
    out: *mut usize,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(
                c.subagent_peek_details()?
                    .brief_blocks
                    .get(block_index)?
                    .lines
                    .get(line_index)?
                    .runs
                    .len(),
            )
        })
    }
}

/// Writes run `run_index` of line `line_index` of brief block `block_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_brief_line_run(
    snapshot: *const MingaChromeSnapshot,
    block_index: usize,
    line_index: usize,
    run_index: usize,
    out: *mut MingaBriefStyledRun,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let run = c
                .subagent_peek_details()?
                .brief_blocks
                .get(block_index)?
                .lines
                .get(line_index)?
                .runs
                .get(run_index)?;
            Some(ffi_brief_run(run))
        })
    }
}

/// Writes table header cell `col_index` of brief block `block_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_brief_table_header(
    snapshot: *const MingaChromeSnapshot,
    block_index: usize,
    col_index: usize,
    out: *mut MingaBriefTableHeaderCell,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let cell = c
                .subagent_peek_details()?
                .brief_blocks
                .get(block_index)?
                .header_cells
                .get(col_index)?;
            Some(MingaBriefTableHeaderCell {
                alignment: cell.alignment.to_wire(),
                run_count: cell.runs.len(),
            })
        })
    }
}

/// Writes run `run_index` of table header cell `col_index` of brief block `block_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_brief_table_header_run(
    snapshot: *const MingaChromeSnapshot,
    block_index: usize,
    col_index: usize,
    run_index: usize,
    out: *mut MingaBriefStyledRun,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let run = c
                .subagent_peek_details()?
                .brief_blocks
                .get(block_index)?
                .header_cells
                .get(col_index)?
                .runs
                .get(run_index)?;
            Some(ffi_brief_run(run))
        })
    }
}

/// Writes the run count of table body cell `(row_index, col_index)` of brief block `block_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_brief_table_cell_len(
    snapshot: *const MingaChromeSnapshot,
    block_index: usize,
    row_index: usize,
    col_index: usize,
    out: *mut usize,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(
                c.subagent_peek_details()?
                    .brief_blocks
                    .get(block_index)?
                    .rows
                    .get(row_index)?
                    .cells
                    .get(col_index)?
                    .runs
                    .len(),
            )
        })
    }
}

/// Writes run `run_index` of table body cell `(row_index, col_index)` of brief block `block_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_subagent_peek_brief_table_cell_run(
    snapshot: *const MingaChromeSnapshot,
    block_index: usize,
    row_index: usize,
    col_index: usize,
    run_index: usize,
    out: *mut MingaBriefStyledRun,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let run = c
                .subagent_peek_details()?
                .brief_blocks
                .get(block_index)?
                .rows
                .get(row_index)?
                .cells
                .get(col_index)?
                .runs
                .get(run_index)?;
            Some(ffi_brief_run(run))
        })
    }
}

/// Whether both snapshots hold the very subagent peek details one frame sent; a NULL `previous` stands for the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_subagent_peek_details(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        same(
            snapshot,
            previous,
            Chrome::same_subagent_peek_details_command,
        )
    }
}
