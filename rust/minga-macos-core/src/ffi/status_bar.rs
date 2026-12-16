//! The status bar and modeline of a [`MingaChromeSnapshot`] (`gui_status_bar`, 0x76).
//!
//! [`minga_chrome_snapshot_status_bar`] writes every section's scalars and strings with a presence flag for each optional one, and the counts of the two indexed lists: the modeline segments ([`minga_chrome_snapshot_status_bar_segment`]) and the echo-line notice's next steps ([`minga_chrome_snapshot_status_bar_message_action`]). [`minga_chrome_snapshot_same_status_bar`] says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies it once. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use minga_frontend_core::Chrome;
use minga_wire::hand::gui_status_bar::{AgentSection, GuiStatusBar, ModelineSegment};

use super::overlays::{NO_BYTES, bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot, MingaEmptyListAction};

/// The committed status bar. A section the BEAM did not send reads as zero and empty, except where a `has_*` flag says whether it was sent.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaStatusBar {
    // 0x01 identity.
    pub content_kind: u8,
    pub mode: u8,
    pub flags: u8,
    // 0x02 cursor.
    pub cursor_line: u32,
    pub cursor_col: u32,
    pub line_count: u32,
    // 0x03 diagnostics.
    pub error_count: u16,
    pub warning_count: u16,
    pub info_count: u16,
    pub hint_count: u16,
    // 0x04 language.
    pub lsp_status: u8,
    pub parser_status: u8,
    // 0x05 git.
    pub git_branch: MingaBytes,
    pub git_added: u16,
    pub git_modified: u16,
    pub git_deleted: u16,
    // 0x06 file. `file_icon_color` is 24-bit RGB.
    pub file_icon: MingaBytes,
    pub file_icon_color: u32,
    pub filename: MingaBytes,
    pub filetype: MingaBytes,
    // 0x07 message and 0x13 its next steps.
    pub message: MingaBytes,
    pub message_action_count: usize,
    // 0x08 recording: 0 for none, else the register's 1-based letter.
    pub macro_register: u8,
    // 0x09 agent. `agent_session` is true for the agent chat variant, which alone carries the model, message count and session status.
    pub has_agent: bool,
    pub agent_session: bool,
    pub model_name: MingaBytes,
    pub message_count: u32,
    pub session_status: u8,
    pub agent_status: u8,
    pub background_count: u16,
    pub background_label: MingaBytes,
    pub active_tool_name: MingaBytes,
    // 0x0A indent.
    pub has_indent: bool,
    pub indent_type: u8,
    pub indent_size: u8,
    // 0x0B modeline, in format 3 or 4; segments are read by index, the left cluster first.
    pub has_modeline: bool,
    pub modeline_format: u8,
    pub left_segment_count: usize,
    pub right_segment_count: usize,
    // 0x0C selection.
    pub selection_mode: u8,
    pub selection_size: u32,
    // 0x0E pending keys.
    pub pending_keys: MingaBytes,
    // 0x10 review, 0x11 its conflict and 0x12 the conflict's key hints.
    pub has_review: bool,
    pub review_path: MingaBytes,
    pub review_freshness: u8,
    pub review_generation: u32,
    pub review_item_id: MingaBytes,
    pub has_review_conflict: bool,
    pub review_conflict_index: u32,
    pub has_review_conflict_keys: bool,
    pub keep_mine_key: MingaBytes,
    pub use_agent_key: MingaBytes,
    // 0x14 needs-you, sent only while some task needs you.
    pub has_needs_you: bool,
    pub needs_you_count: u16,
}

impl Default for MingaStatusBar {
    fn default() -> Self {
        Self {
            content_kind: 0,
            mode: 0,
            flags: 0,
            cursor_line: 0,
            cursor_col: 0,
            line_count: 0,
            error_count: 0,
            warning_count: 0,
            info_count: 0,
            hint_count: 0,
            lsp_status: 0,
            parser_status: 0,
            git_branch: NO_BYTES,
            git_added: 0,
            git_modified: 0,
            git_deleted: 0,
            file_icon: NO_BYTES,
            file_icon_color: 0,
            filename: NO_BYTES,
            filetype: NO_BYTES,
            message: NO_BYTES,
            message_action_count: 0,
            macro_register: 0,
            has_agent: false,
            agent_session: false,
            model_name: NO_BYTES,
            message_count: 0,
            session_status: 0,
            agent_status: 0,
            background_count: 0,
            background_label: NO_BYTES,
            active_tool_name: NO_BYTES,
            has_indent: false,
            indent_type: 0,
            indent_size: 0,
            has_modeline: false,
            modeline_format: 0,
            left_segment_count: 0,
            right_segment_count: 0,
            selection_mode: 0,
            selection_size: 0,
            pending_keys: NO_BYTES,
            has_review: false,
            review_path: NO_BYTES,
            review_freshness: 0,
            review_generation: 0,
            review_item_id: NO_BYTES,
            has_review_conflict: false,
            review_conflict_index: 0,
            has_review_conflict_keys: false,
            keep_mine_key: NO_BYTES,
            use_agent_key: NO_BYTES,
            has_needs_you: false,
            needs_you_count: 0,
        }
    }
}

/// One modeline segment (docs/GUI_PROTOCOL.md, 0x76 `ModelineSegments`). `fg` and `bg` are 24-bit RGB; `flags` bit 0 says the segment has a compact form; `icon` and `detail` are empty in format 3.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaModelineSegment {
    pub name: MingaBytes,
    pub fg: u32,
    pub bg: u32,
    pub attrs: u8,
    pub text: MingaBytes,
    pub target: MingaBytes,
    pub drop: u8,
    pub flags: u8,
    pub state: u8,
    pub compact: MingaBytes,
    pub key: MingaBytes,
    pub label: MingaBytes,
    pub icon: MingaBytes,
    pub detail: MingaBytes,
}

impl Default for MingaModelineSegment {
    fn default() -> Self {
        Self {
            name: NO_BYTES,
            fg: 0,
            bg: 0,
            attrs: 0,
            text: NO_BYTES,
            target: NO_BYTES,
            drop: 0,
            flags: 0,
            state: 0,
            compact: NO_BYTES,
            key: NO_BYTES,
            label: NO_BYTES,
            icon: NO_BYTES,
            detail: NO_BYTES,
        }
    }
}

fn header(bar: &GuiStatusBar) -> MingaStatusBar {
    let mut out = MingaStatusBar::default();
    if let Some(identity) = &bar.identity {
        out.content_kind = identity.content_kind;
        out.mode = identity.mode;
        out.flags = identity.flags;
    }
    if let Some(cursor) = &bar.cursor {
        out.cursor_line = cursor.line;
        out.cursor_col = cursor.col;
        out.line_count = cursor.line_count;
    }
    if let Some(diagnostics) = &bar.diagnostics {
        out.error_count = diagnostics.errors;
        out.warning_count = diagnostics.warnings;
        out.info_count = diagnostics.info;
        out.hint_count = diagnostics.hints;
    }
    if let Some(language) = &bar.language {
        out.lsp_status = language.lsp_status;
        out.parser_status = language.parser_status;
    }
    if let Some(git) = &bar.git {
        out.git_branch = bytes(&git.branch);
        out.git_added = git.added;
        out.git_modified = git.modified;
        out.git_deleted = git.deleted;
    }
    if let Some(file) = &bar.file {
        out.file_icon = bytes(&file.icon);
        out.file_icon_color = file.icon_color;
        out.filename = bytes(&file.filename);
        out.filetype = bytes(&file.filetype);
    }
    if let Some(message) = &bar.message {
        out.message = bytes(&message.text);
    }
    out.message_action_count = bar.message_actions.as_ref().map_or(0, Vec::len);
    if let Some(recording) = &bar.recording {
        out.macro_register = recording.macro_register;
    }
    if let Some(agent) = &bar.agent {
        out.has_agent = true;
        let activity = match agent {
            AgentSection::Buffer(activity) => activity,
            AgentSection::Agent(session) => {
                out.agent_session = true;
                out.model_name = bytes(&session.model_name);
                out.message_count = session.message_count;
                out.session_status = session.session_status.to_wire();
                &session.activity
            }
        };
        out.agent_status = activity.agent_status.to_wire();
        out.background_count = activity.background_count;
        out.background_label = bytes(&activity.background_label);
        out.active_tool_name = bytes(&activity.active_tool_name);
    }
    if let Some(indent) = &bar.indent {
        out.has_indent = true;
        out.indent_type = indent.indent_type;
        out.indent_size = indent.indent_size;
    }
    if let Some(modeline) = &bar.modeline {
        out.has_modeline = true;
        out.modeline_format = modeline.format;
        out.left_segment_count = modeline.left_segments.len();
        out.right_segment_count = modeline.right_segments.len();
    }
    if let Some(selection) = &bar.selection {
        out.selection_mode = selection.selection_mode;
        out.selection_size = selection.selection_size;
    }
    if let Some(pending) = &bar.pending_keys {
        out.pending_keys = bytes(&pending.keys);
    }
    if let Some(review) = &bar.review {
        out.has_review = true;
        out.review_path = bytes(&review.path);
        out.review_freshness = review.freshness;
        out.review_generation = review.generation;
        out.review_item_id = bytes(&review.item_id);
    }
    if let Some(conflict) = bar.review_conflict {
        out.has_review_conflict = true;
        out.review_conflict_index = conflict.conflict_index;
    }
    if let Some(keys) = &bar.review_conflict_keys {
        out.has_review_conflict_keys = true;
        out.keep_mine_key = bytes(&keys.keep_mine_key);
        out.use_agent_key = bytes(&keys.use_agent_key);
    }
    if let Some(needs_you) = bar.needs_you {
        out.has_needs_you = true;
        out.needs_you_count = needs_you.needs_you_count;
    }
    out
}

fn segment(s: &ModelineSegment) -> MingaModelineSegment {
    MingaModelineSegment {
        name: bytes(&s.name),
        fg: s.fg,
        bg: s.bg,
        attrs: s.attrs,
        text: bytes(&s.text),
        target: bytes(&s.target),
        drop: s.drop,
        flags: s.flags,
        state: s.state,
        compact: bytes(&s.compact),
        key: bytes(&s.key),
        label: bytes(&s.label),
        icon: bytes(&s.icon),
        detail: bytes(&s.detail),
    }
}

/// Writes the committed status bar. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_status_bar(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaStatusBar,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { read_into(snapshot, out, |c| c.status_bar().map(header)) }
}

/// Writes modeline segment `index` of the right cluster when `right`, else of the left one. Returns false when there is no status bar, no modeline, or no such segment.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_status_bar_segment(
    snapshot: *const MingaChromeSnapshot,
    right: bool,
    index: usize,
    out: *mut MingaModelineSegment,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let modeline = c.status_bar()?.modeline.as_ref()?;
            let cluster = if right {
                &modeline.right_segments
            } else {
                &modeline.left_segments
            };
            cluster.get(index).map(segment)
        })
    }
}

/// Writes the echo-line notice's next step `index` (section 0x13). Returns false when there is no such step.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_status_bar_message_action(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEmptyListAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let action = c.status_bar()?.message_actions.as_ref()?.get(index)?;
            Some(MingaEmptyListAction {
                id: bytes(&action.id),
                key: bytes(&action.key),
                label: bytes(&action.label),
            })
        })
    }
}

/// Whether `snapshot` holds the very status bar command `previous` holds, so no frame between them sent it again (even unchanged). NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_status_bar(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_status_bar_command) }
}
