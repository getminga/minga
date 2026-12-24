//! The shell chrome of a [`MingaChromeSnapshot`]: notifications (`gui_notifications`, 0x99), the edit timeline (`gui_edit_timeline`, 0x9B), the empty state (`gui_empty_state`, 0xA5), config state (`gui_config_state`, 0x97), the menu bar (`gui_menu_bar`, 0xAD), and the committed theme (`gui_theme`, 0x74).
//!
//! Each surface has a header accessor that writes its scalars and child counts, indexed child accessors, and a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once. The theme is the committed model's own, read slot by slot. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use minga_frontend_core::Chrome;
use minga_frontend_core::chrome::NOTIFICATIONS_VERSION;
use minga_wire::generated::messages::{GuiNewProjectModal, NotificationCard};
use minga_wire::hand::gui_config_state::{ConfigOption, OptionValue};
use minga_wire::hand::gui_edit_timeline::TimelineVisibility;
use minga_wire::hand::gui_empty_state::{EmptyStateHome, EmptyStateSection, GuiEmptyState};

use super::overlays::{bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot};

/// The last notification list since the last keyframe: its payload version and how many cards it holds, read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaNotifications {
    pub version: u8,
    pub count: usize,
}

/// One notification card. `level` is the wire byte (0 info, 1 warning, 2 error, 3 success, 4 progress); `auto_dismiss_ms` is `u32::MAX` for a card that stays. Its actions are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaNotification {
    pub id: MingaBytes,
    pub level: u8,
    pub flags: u8,
    pub created_at: u64,
    pub updated_at: u64,
    pub auto_dismiss_ms: u32,
    pub title: MingaBytes,
    pub body: MingaBytes,
    pub source: MingaBytes,
    pub repeat_count: u16,
    pub action_count: usize,
}

/// One action on a notification card.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaNotificationAction {
    pub id: MingaBytes,
    pub label: MingaBytes,
    pub key: MingaBytes,
}

/// The last edit timeline since the last keyframe. `visible` is 1 when shown; `generation` is 0 while hidden. Its entries and files are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaEditTimeline {
    pub visible: u8,
    pub viewing_index: u16,
    pub generation: u32,
    pub entry_count: usize,
    pub file_count: usize,
}

/// One edit timeline entry. `entry_id` is empty while the timeline is hidden, which sends none.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaEditTimelineEntry {
    pub index: u8,
    pub tool_name: MingaBytes,
    pub timestamp_delta: u32,
    pub entry_id: MingaBytes,
}

/// One file the edit timeline touched.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaEditTimelineFile {
    pub path: MingaBytes,
    pub entry_count: u8,
    pub lines_added: u32,
    pub lines_removed: u32,
    pub review_status: u8,
}

/// The visible project home: its header, composer state, provider summary, and how many sections it has, read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaEmptyState {
    pub version: u8,
    pub place: u8,
    pub title: MingaBytes,
    pub path: MingaBytes,
    pub project_icon: MingaBytes,
    pub git_branch: MingaBytes,
    pub git_changed_count: u32,
    pub last_commit_age: MingaBytes,
    pub folder_note: MingaBytes,
    pub needs_you_count: u16,
    pub working_count: u16,
    pub review_label: MingaBytes,
    pub review_shortcut: MingaBytes,
    pub status: MingaBytes,
    pub note: MingaBytes,
    pub focused_id: MingaBytes,
    pub composer_focused: u8,
    pub composer_text: MingaBytes,
    pub composer_target_label: MingaBytes,
    pub composer_is_scratch: u8,
    pub composer_placeholder: MingaBytes,
    pub composer_focus_hint: MingaBytes,
    pub model_label: MingaBytes,
    pub thinking_label: MingaBytes,
    pub provider_status: u8,
    pub installing_label: MingaBytes,
    pub section_count: usize,
}

/// One project home section. `section_id` is the wire byte; its items are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaEmptyStateSection {
    pub section_id: u8,
    pub title: MingaBytes,
    pub empty: MingaBytes,
    pub active_count: u16,
    pub item_count: usize,
}

/// One project home row. `kind` is the wire byte; `icon_color` is 0xRRGGBB.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaEmptyStateItem {
    pub kind: u8,
    pub id: MingaBytes,
    pub label: MingaBytes,
    pub detail: MingaBytes,
    pub meta: MingaBytes,
    pub jump_key: MingaBytes,
    pub chord: MingaBytes,
    pub icon: MingaBytes,
    pub icon_color: u32,
    pub icon_kind: u8,
    pub state: MingaBytes,
    pub state_code: u8,
    pub group: u8,
    pub flags: u8,
    pub needs_you_count: u16,
    pub working_count: u16,
    pub branch: MingaBytes,
    pub changed_count: u32,
    pub open_files_count: u16,
    pub git_status: MingaBytes,
    pub line_hint: MingaBytes,
    pub dir_path: MingaBytes,
    pub filename: MingaBytes,
    pub error_count: u16,
    pub recency_label: MingaBytes,
    pub target_label: MingaBytes,
    pub snippet: MingaBytes,
}

/// The window-level New project modal (`gui_new_project_modal`, 0xBD).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaNewProjectModal {
    pub visible: u8,
    pub is_existing_git: u8,
    pub submitting: u8,
    pub can_submit: u8,
    pub title: MingaBytes,
    pub path_text: MingaBytes,
    pub resolved_path: MingaBytes,
    pub error: MingaBytes,
    pub status_text: MingaBytes,
    pub create_hint: MingaBytes,
    pub submit_label: MingaBytes,
    pub submit_key: MingaBytes,
    pub cancel_label: MingaBytes,
    pub cancel_key: MingaBytes,
    pub step_count: usize,
}

/// The last config state: how many options, theme previews and keybindings it holds, each read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaConfigState {
    pub option_count: usize,
    pub theme_preview_count: usize,
    pub keybinding_count: usize,
}

/// One option and its value. `value_type` is the wire tag: 1 boolean (`bool_value`), 2 integer (`int_value`), 3 string and 4 atom (`text`), 5 float (`float_bits`, the IEEE 754 bits).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaConfigOption {
    pub name: MingaBytes,
    pub value_type: u8,
    pub bool_value: bool,
    pub int_value: i32,
    pub float_bits: u64,
    pub text: MingaBytes,
}

/// One built-in theme preview; colours are 0xRRGGBB.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaThemePreview {
    pub display_name: MingaBytes,
    pub atom: MingaBytes,
    pub editor_bg: u32,
    pub editor_fg: u32,
    pub accent: u32,
}

/// One keybinding the settings panel lists.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaConfigKeybinding {
    pub mode: MingaBytes,
    pub key: MingaBytes,
    pub command: MingaBytes,
    pub description: MingaBytes,
}

/// The last menu bar: how many items it holds, read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaMenuBar {
    pub item_count: usize,
}

/// One menu bar item. `kind` is the wire byte (0 command, 1 group).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaMenuBarItem {
    pub path: MingaBytes,
    pub label: MingaBytes,
    pub section: MingaBytes,
    pub kind: u8,
    pub command: MingaBytes,
    pub platform_key: MingaBytes,
}

/// The committed theme: how many slots it colours, read by index in ascending slot order.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTheme {
    pub slot_count: usize,
}

/// One theme slot and its colour, 0xRRGGBB.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaThemeColor {
    pub slot: u8,
    pub rgb: u32,
}

fn card(chrome: &Chrome, index: usize) -> Option<&NotificationCard> {
    chrome.notification_list()?.get(index)
}

fn home(chrome: &Chrome) -> Option<&EmptyStateHome> {
    match chrome.empty_state()? {
        GuiEmptyState::Visible(home) => Some(home),
        GuiEmptyState::Hidden => None,
    }
}

fn new_project_modal(chrome: &Chrome) -> Option<&GuiNewProjectModal> {
    chrome.new_project_modal()
}

fn section(chrome: &Chrome, index: usize) -> Option<&EmptyStateSection> {
    home(chrome)?.sections.get(index)
}

fn option(option: &ConfigOption) -> MingaConfigOption {
    let mut out = MingaConfigOption {
        name: bytes(&option.name),
        ..MingaConfigOption::default()
    };
    match &option.value {
        OptionValue::Bool(value) => {
            out.value_type = 1;
            out.bool_value = *value;
        }
        OptionValue::Integer(value) => {
            out.value_type = 2;
            out.int_value = *value;
        }
        OptionValue::String(text) => {
            out.value_type = 3;
            out.text = bytes(text);
        }
        OptionValue::Atom(text) => {
            out.value_type = 4;
            out.text = bytes(text);
        }
        OptionValue::Float(bits) => {
            out.value_type = 5;
            out.float_bits = *bits;
        }
    }
    out
}

// --- Notifications ---

/// Writes the last notification list. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_notifications(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaNotifications,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let list = c.notification_list()?;
            Some(MingaNotifications {
                version: NOTIFICATIONS_VERSION,
                count: list.len(),
            })
        })
    }
}

/// Writes notification `index`. Returns false when there is no such card.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_notification(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaNotification,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let n = card(c, index)?;
            Some(MingaNotification {
                id: bytes(&n.id),
                level: n.level.to_wire(),
                flags: n.flags,
                created_at: n.created_at,
                updated_at: n.updated_at,
                auto_dismiss_ms: n.auto_dismiss_ms,
                title: bytes(&n.title),
                body: bytes(&n.body),
                source: bytes(&n.source),
                repeat_count: n.repeat_count,
                action_count: n.actions.len(),
            })
        })
    }
}

/// Writes action `action` of notification `index`. Returns false when there is no such action.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_notification_action(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    action: usize,
    out: *mut MingaNotificationAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let a = card(c, index)?.actions.get(action)?;
            Some(MingaNotificationAction {
                id: bytes(&a.id),
                label: bytes(&a.label),
                key: bytes(&a.key),
            })
        })
    }
}

/// Whether both hold the very notification list one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_notifications(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_notifications_command) }
}

// --- Edit timeline ---

/// Writes the last edit timeline, hidden or not. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_edit_timeline(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaEditTimeline,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let t = c.edit_timeline()?;
            let (visible, generation) = match &t.visibility {
                TimelineVisibility::Hidden => (0, 0),
                TimelineVisibility::Visible { generation, .. } => (1, *generation),
            };
            Some(MingaEditTimeline {
                visible,
                viewing_index: t.viewing_index,
                generation,
                entry_count: t.entries.len(),
                file_count: t.files.len(),
            })
        })
    }
}

/// Writes edit timeline entry `index`. Returns false when there is no such entry.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_edit_timeline_entry(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEditTimelineEntry,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let t = c.edit_timeline()?;
            let e = t.entries.get(index)?;
            let entry_id = match &t.visibility {
                TimelineVisibility::Visible { entry_ids, .. } => {
                    entry_ids.get(index).map_or(&[][..], Vec::as_slice)
                }
                TimelineVisibility::Hidden => &[],
            };
            Some(MingaEditTimelineEntry {
                index: e.index,
                tool_name: bytes(&e.tool_name),
                timestamp_delta: e.timestamp_delta,
                entry_id: bytes(entry_id),
            })
        })
    }
}

/// Writes edit timeline file `index`. Returns false when there is no such file.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_edit_timeline_file(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEditTimelineFile,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let f = c.edit_timeline()?.files.get(index)?;
            Some(MingaEditTimelineFile {
                path: bytes(&f.path),
                entry_count: f.entry_count,
                lines_added: f.lines_added,
                lines_removed: f.lines_removed,
                review_status: f.review_status,
            })
        })
    }
}

/// Whether both hold the very edit timeline one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_edit_timeline(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_edit_timeline_command) }
}

// --- Empty state ---

/// Writes the visible project home. Returns false while it is hidden or no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_empty_state(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaEmptyState,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let h = home(c)?;
            Some(MingaEmptyState {
                version: h.version,
                place: h.place,
                title: bytes(&h.title),
                path: bytes(&h.path),
                project_icon: bytes(&h.project_icon),
                git_branch: bytes(&h.git_branch),
                git_changed_count: h.git_changed_count,
                last_commit_age: bytes(&h.last_commit_age),
                folder_note: bytes(&h.folder_note),
                needs_you_count: h.needs_you_count,
                working_count: h.working_count,
                review_label: bytes(&h.review_label),
                review_shortcut: bytes(&h.review_shortcut),
                status: bytes(&h.status),
                note: bytes(&h.note),
                focused_id: bytes(&h.focused_id),
                composer_focused: h.composer_focused,
                composer_text: bytes(&h.composer_text),
                composer_target_label: bytes(&h.composer_target_label),
                composer_is_scratch: h.composer_is_scratch,
                composer_placeholder: bytes(&h.composer_placeholder),
                composer_focus_hint: bytes(&h.composer_focus_hint),
                model_label: bytes(&h.model_label),
                thinking_label: bytes(&h.thinking_label),
                provider_status: h.provider_status,
                installing_label: bytes(&h.installing_label),
                section_count: h.sections.len(),
            })
        })
    }
}

/// Writes project home section `index`. Returns false when there is no such section.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_empty_state_section(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEmptyStateSection,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let s = section(c, index)?;
            Some(MingaEmptyStateSection {
                section_id: s.section_id.to_wire(),
                title: bytes(&s.title),
                empty: bytes(&s.empty),
                active_count: s.active_count,
                item_count: s.items.len(),
            })
        })
    }
}

/// Writes item `item` of project home section `index`. Returns false when there is no such item.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_empty_state_item(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    item: usize,
    out: *mut MingaEmptyStateItem,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let i = section(c, index)?.items.get(item)?;
            Some(MingaEmptyStateItem {
                kind: i.kind.to_wire(),
                id: bytes(&i.id),
                label: bytes(&i.label),
                detail: bytes(&i.detail),
                meta: bytes(&i.meta),
                jump_key: bytes(&i.jump_key),
                chord: bytes(&i.chord),
                icon: bytes(&i.icon),
                icon_color: i.icon_color,
                icon_kind: i.icon_kind,
                state: bytes(&i.state),
                state_code: i.state_code,
                group: i.group,
                flags: i.flags,
                needs_you_count: i.needs_you_count,
                working_count: i.working_count,
                branch: bytes(&i.branch),
                changed_count: i.changed_count,
                open_files_count: i.open_files_count,
                git_status: bytes(&i.git_status),
                line_hint: bytes(&i.line_hint),
                dir_path: bytes(&i.dir_path),
                filename: bytes(&i.filename),
                error_count: i.error_count,
                recency_label: bytes(&i.recency_label),
                target_label: bytes(&i.target_label),
                snippet: bytes(&i.snippet),
            })
        })
    }
}

/// Whether both hold the very empty state one frame sent, hidden or not. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_empty_state(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_empty_state_command) }
}

// --- New project modal (0xBD) ---

/// Writes the last New project modal (`gui_new_project_modal`, 0xBD). Returns false when no frame since the last keyframe sent one or `visible == 0`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_new_project_modal(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaNewProjectModal,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let m = new_project_modal(c)?;
            if m.visible == 0 {
                return None;
            }
            Some(MingaNewProjectModal {
                visible: m.visible,
                is_existing_git: m.is_existing_git,
                submitting: m.submitting,
                can_submit: m.can_submit,
                title: bytes(&m.title),
                path_text: bytes(&m.path_text),
                resolved_path: bytes(&m.resolved_path),
                error: bytes(&m.error),
                status_text: bytes(&m.status_text),
                create_hint: bytes(&m.create_hint),
                submit_label: bytes(&m.submit_label),
                submit_key: bytes(&m.submit_key),
                cancel_label: bytes(&m.cancel_label),
                cancel_key: bytes(&m.cancel_key),
                step_count: m.steps.len(),
            })
        })
    }
}

/// Writes step label `index` of the visible New project modal. Returns false when there is no such step.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_new_project_modal_step(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaBytes,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let m = new_project_modal(c)?;
            if m.visible == 0 {
                return None;
            }
            Some(bytes(&m.steps.get(index)?.label))
        })
    }
}

/// Whether both hold the very New project modal one frame sent, hidden or not. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_new_project_modal(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_new_project_modal_command) }
}

// --- Config state ---

/// Writes the last config state. Returns false before any frame sent one; a keyframe keeps it.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_config_state(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaConfigState,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let s = c.config_state()?;
            Some(MingaConfigState {
                option_count: s.options.len(),
                theme_preview_count: s.theme_previews.len(),
                keybinding_count: s.keybindings.len(),
            })
        })
    }
}

/// Writes config option `index`, in wire order. Returns false when there is no such option.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_config_option(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaConfigOption,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.config_state()?.options.get(index).map(option)
        })
    }
}

/// Writes theme preview `index`. Returns false when there is no such preview.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_config_theme_preview(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaThemePreview,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let p = c.config_state()?.theme_previews.get(index)?;
            Some(MingaThemePreview {
                display_name: bytes(&p.display_name),
                atom: bytes(&p.atom),
                editor_bg: p.editor_bg,
                editor_fg: p.editor_fg,
                accent: p.accent,
            })
        })
    }
}

/// Writes keybinding `index`. Returns false when there is no such keybinding.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_config_keybinding(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaConfigKeybinding,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let k = c.config_state()?.keybindings.get(index)?;
            Some(MingaConfigKeybinding {
                mode: bytes(&k.mode),
                key: bytes(&k.key),
                command: bytes(&k.command),
                description: bytes(&k.description),
            })
        })
    }
}

/// Whether both hold the very config state one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_config_state(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_config_state_command) }
}

// --- Menu bar ---

/// Writes the last menu bar. Returns false before any frame sent one; a keyframe keeps it.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_menu_bar(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaMenuBar,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            Some(MingaMenuBar {
                item_count: c.menu_bar()?.items.len(),
            })
        })
    }
}

/// Writes menu bar item `index`. Returns false when there is no such item.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_menu_bar_item(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaMenuBarItem,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let i = c.menu_bar()?.items.get(index)?;
            Some(MingaMenuBarItem {
                path: bytes(&i.path),
                label: bytes(&i.label),
                section: bytes(&i.section),
                kind: i.kind.to_wire(),
                command: bytes(&i.command),
                platform_key: bytes(&i.platform_key),
            })
        })
    }
}

/// Whether both hold the very menu bar one frame sent. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_menu_bar(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_menu_bar_command) }
}

// --- Theme ---

/// Writes the committed theme. Returns false before the first frame, which must carry one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_theme(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaTheme,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let colors = c.theme().colors();
            (!colors.is_empty()).then_some(MingaTheme {
                slot_count: colors.len(),
            })
        })
    }
}

/// Writes theme colour `index`, in ascending slot order. Returns false when there is no such colour.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_theme_color(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaThemeColor,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let color = c.theme().colors().get(index)?;
            Some(MingaThemeColor {
                slot: color.slot,
                rgb: color.rgb,
            })
        })
    }
}

/// Whether both hold the very theme one `gui_theme` set; a theme sent again, even unchanged, is a new one. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_theme(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_theme) }
}
