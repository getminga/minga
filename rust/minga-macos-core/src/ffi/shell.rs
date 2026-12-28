//! The shell chrome of a [`MingaChromeSnapshot`]: notifications (`gui_notifications`, 0x99), the empty state (`gui_empty_state`, 0xA5), config state (`gui_config_state`, 0x97), the menu bar (`gui_menu_bar`, 0xAD), and the committed theme (`gui_theme`, 0x74).
//!
//! Each surface has a header accessor that writes its scalars and child counts, indexed child accessors, and a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once. The theme is the committed model's own, read slot by slot. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use minga_frontend_core::Chrome;
use minga_frontend_core::chrome::NOTIFICATIONS_VERSION;
use minga_wire::generated::messages::{GuiNewProjectModal, GuiOnboarding, NotificationCard};
use minga_wire::hand::gui_config_state::{ConfigOption, OptionValue};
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
    pub composer_image_offer: u64,
    pub composer_image_count: usize,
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

fn onboarding(chrome: &Chrome) -> Option<&GuiOnboarding> {
    chrome.onboarding().filter(|o| o.visible != 0)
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
                composer_image_offer: h.composer_image_offer,
                composer_image_count: h.composer_images.len(),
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

/// An image attached to the Home composer. The filename is borrowed from the snapshot.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaHomeImage {
    pub id: u64,
    pub name: MingaBytes,
}

/// Writes Home composer image `index`, or returns false when there is no such image.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_home_image(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaHomeImage,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let image = home(c)?.composer_images.get(index)?;
            Some(MingaHomeImage {
                id: image.id,
                name: bytes(&image.name),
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

// --- Onboarding (0xBE) ---

/// One step in `gui_onboarding` (0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingStep {
    pub id: MingaBytes,
    pub label: MingaBytes,
    pub subtitle: MingaBytes,
    pub completed: u8,
}

/// A key hint pill on an editing-model option card.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingKeyHint {
    pub key: MingaBytes,
    pub label: MingaBytes,
    pub tone: u8,
}

/// An editing-model option card in Step 1 (`Keys`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingEditingModelOption {
    pub id: u8,
    pub title: MingaBytes,
    pub badge: MingaBytes,
    pub description: MingaBytes,
    pub selected: u8,
    pub hint_count: usize,
}

/// A live workflow preview row in Step 1 (`Keys`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingPreviewRow {
    pub description: MingaBytes,
    pub key: MingaBytes,
}

/// A palette preview row in Step 1 (`Keys`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingPaletteItem {
    pub label: MingaBytes,
    pub key: MingaBytes,
    pub muted: u8,
}

/// A theme card option in Step 2 (`Appearance`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingThemeOption {
    pub id: MingaBytes,
    pub label: MingaBytes,
    pub description: MingaBytes,
    pub selected: u8,
}

/// A monospace font option in Step 2 (`Appearance`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingFontOption {
    pub name: MingaBytes,
    pub bundled: u8,
    pub installed: u8,
    pub selected: u8,
}

/// A syntax-toned token inside a preview line.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingToken {
    pub text: MingaBytes,
    pub tone: u8,
}

/// A line in the config preview or Step 2 sample code preview.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingConfigPreviewLine {
    pub line_number: u16,
    pub is_active_step: u8,
    pub twist_kind: u8,
    pub token_count: usize,
}

/// Header fields of `gui_onboarding` (0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingHeader {
    pub header_subtitle: MingaBytes,
    pub config_path_display: MingaBytes,
    pub save_error: MingaBytes,
    pub status_label: MingaBytes,
}

/// Step 1 (`Keys`) section fields of `gui_onboarding` (0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingKeysSection {
    pub editing_model: u8,
    pub option_count: usize,
    pub preview_title: MingaBytes,
    pub preview_badge: MingaBytes,
    pub preview_row_count: usize,
    pub palette_title: MingaBytes,
    pub palette_crumb: MingaBytes,
    pub palette_item_count: usize,
}

/// Step 2 (`Appearance`) section fields of `gui_onboarding` (0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingAppearanceSection {
    pub theme: MingaBytes,
    pub theme_option_count: usize,
    pub font_family: MingaBytes,
    pub font_option_count: usize,
    pub custom_font_selected: u8,
    pub custom_font_text: MingaBytes,
    pub custom_font_focused: u8,
    pub custom_font_status: u8,
    pub custom_font_status_text: MingaBytes,
    pub font_size: u8,
    pub font_ligatures: u8,
    pub font_zoom_hint: MingaBytes,
    pub ligature_sample: MingaBytes,
    pub sample_line_count: usize,
}

/// Footer and navigation chrome fields of `gui_onboarding` (0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingNav {
    pub can_back: u8,
    pub can_next: u8,
    pub next_label: MingaBytes,
    pub next_key: MingaBytes,
    pub back_label: MingaBytes,
    pub back_key: MingaBytes,
    pub skip_label: MingaBytes,
    pub skip_key: MingaBytes,
    pub footer_move_key: MingaBytes,
    pub footer_move_label: MingaBytes,
    pub footer_next_key: MingaBytes,
    pub footer_next_label: MingaBytes,
}

/// One curated AI plugin row on Step 3 (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingAiPlugin {
    pub id: MingaBytes,
    pub name: MingaBytes,
    pub description: MingaBytes,
    pub cli_name: MingaBytes,
    pub cli_status: u8,
    pub cli_status_text: MingaBytes,
    pub install_guidance: MingaBytes,
    pub selected: u8,
    pub restart_hint: MingaBytes,
}

/// Apple Intelligence default-model state on Step 3 (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingAppleIntelligence {
    pub visible: u8,
    pub status: u8,
    pub reason: MingaBytes,
    pub selected: u8,
    pub can_toggle: u8,
    pub source_label: MingaBytes,
    pub label: MingaBytes,
}

/// ChatGPT OAuth status on Step 3 (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingOAuthState {
    pub status: u8,
    pub error: MingaBytes,
    pub status_label: MingaBytes,
    pub action_label: MingaBytes,
}

/// One Direct API key provider option on Step 3 (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingApiKeyProvider {
    pub id: MingaBytes,
    pub label: MingaBytes,
    pub placeholder: MingaBytes,
}

/// One BEAM-masked saved Direct API key chip on Step 3 (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingSavedApiKey {
    pub provider_id: MingaBytes,
    pub provider_label: MingaBytes,
    pub masked_value: MingaBytes,
}

/// One discovered or manual model entry for the new company gateway draft (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingGatewayModel {
    pub id: MingaBytes,
    pub selected: u8,
    pub tools: u8,
    pub context_window: u32,
    pub max_output: u32,
}

/// Company gateway state and new-gateway draft (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingGateway {
    pub expanded: u8,
    pub has_existing: u8,
    pub existing_guidance: MingaBytes,
    pub name: MingaBytes,
    pub base_url: MingaBytes,
    pub has_token: u8,
    pub verify_status: u8,
    pub verify_error: MingaBytes,
    pub validation_error: MingaBytes,
    pub discovered_model_count: usize,
    pub manual_model_count: usize,
    pub can_verify: u8,
    pub has_draft: u8,
}

/// Step 3 (AI and models) section of `gui_onboarding` (0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingAiSection {
    pub plugin_count: usize,
    pub apple_intelligence: MingaOnboardingAppleIntelligence,
    pub oauth: MingaOnboardingOAuthState,
    pub api_key_provider_count: usize,
    pub saved_api_key_count: usize,
    pub gateway: MingaOnboardingGateway,
    pub credentials_note: MingaBytes,
    pub config_preview_footnote: MingaBytes,
}

/// Shared Finish result carried in `gui_onboarding` (0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingFinishResult {
    pub phase: u8,
    pub apply_outcome: u8,
    pub status_text: MingaBytes,
    pub recovery_text: MingaBytes,
    pub restart_summary: MingaBytes,
    pub can_retry: u8,
    pub can_open_home: u8,
    pub can_continue_to_home: u8,
}

/// One MCP harness integration row on Step 4 (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingMcpHarness {
    pub id: MingaBytes,
    pub label: MingaBytes,
    pub detected: u8,
    pub selectable: u8,
    pub selected: u8,
    pub install_hint: MingaBytes,
    pub result: u8,
    pub result_detail: MingaBytes,
}

/// One configured remote SSH host endpoint on Step 4 (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingRemoteHost {
    pub id: MingaBytes,
    pub display: MingaBytes,
    pub host: MingaBytes,
    pub user: MingaBytes,
    pub has_port: u8,
    pub port: u16,
}

/// Step 4 (`Integrations`) section of `gui_onboarding` (0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingIntegrationsSection {
    pub mcp_mode: u8,
    pub mcp_summary: MingaBytes,
    pub harness_count: usize,
    pub remote_host_count: usize,
    pub remote_draft: MingaBytes,
    pub can_add_remote: u8,
    pub remote_error: MingaBytes,
}

/// One optional editor extension row on Step 5 (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingExtensionOption {
    pub id: MingaBytes,
    pub label: MingaBytes,
    pub recommended: u8,
    pub selected: u8,
    pub supports_hex: u8,
    pub supported_sources_note: MingaBytes,
}

/// One ordered `ON FINISH` checklist row on Step 5 (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingFinishTask {
    pub id: MingaBytes,
    pub label: MingaBytes,
    pub status: u8,
    pub detail: MingaBytes,
}

/// Step 5 (`Extras`) section of `gui_onboarding` (0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboardingExtrasSection {
    pub install_cli: u8,
    pub cli_already_installed: u8,
    pub cli_status_note: MingaBytes,
    pub approval_mode: u8,
    pub sandbox_enabled: u8,
    pub sandbox_available: u8,
    pub sandbox_status_note: MingaBytes,
    pub sandbox_tooltip: MingaBytes,
    pub extension_source: u8,
    pub extension_count: usize,
    pub finish_task_count: usize,
}

/// The `Servus.` onboarding wizard (`gui_onboarding`, 0xBE).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOnboarding {
    pub visible: u8,
    pub step_index: u8,
    pub step_count: usize,
    pub header: MingaOnboardingHeader,
    pub keys: MingaOnboardingKeysSection,
    pub appearance: MingaOnboardingAppearanceSection,
    pub config_preview_line_count: usize,
    pub nav: MingaOnboardingNav,
    pub ai: MingaOnboardingAiSection,
    pub finish: MingaOnboardingFinishResult,
    pub integrations: MingaOnboardingIntegrationsSection,
    pub extras: MingaOnboardingExtrasSection,
}

/// Writes the last visible `Servus.` onboarding wizard (`gui_onboarding`, 0xBE). Returns false when hidden or absent.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaOnboarding,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let o = onboarding(c)?;
            Some(MingaOnboarding {
                visible: o.visible,
                step_index: o.step_index,
                step_count: o.steps.len(),
                header: MingaOnboardingHeader {
                    header_subtitle: bytes(&o.header.header_subtitle),
                    config_path_display: bytes(&o.header.config_path_display),
                    save_error: bytes(&o.header.save_error),
                    status_label: bytes(&o.header.status_label),
                },
                keys: MingaOnboardingKeysSection {
                    editing_model: o.keys.editing_model.to_wire(),
                    option_count: o.keys.options.len(),
                    preview_title: bytes(&o.keys.preview_title),
                    preview_badge: bytes(&o.keys.preview_badge),
                    preview_row_count: o.keys.preview_rows.len(),
                    palette_title: bytes(&o.keys.palette_title),
                    palette_crumb: bytes(&o.keys.palette_crumb),
                    palette_item_count: o.keys.palette_items.len(),
                },
                appearance: MingaOnboardingAppearanceSection {
                    theme: bytes(&o.appearance.theme),
                    theme_option_count: o.appearance.theme_options.len(),
                    font_family: bytes(&o.appearance.font_family),
                    font_option_count: o.appearance.font_options.len(),
                    custom_font_selected: o.appearance.custom_font_selected,
                    custom_font_text: bytes(&o.appearance.custom_font_text),
                    custom_font_focused: o.appearance.custom_font_focused,
                    custom_font_status: o.appearance.custom_font_status.to_wire(),
                    custom_font_status_text: bytes(&o.appearance.custom_font_status_text),
                    font_size: o.appearance.font_size,
                    font_ligatures: o.appearance.font_ligatures,
                    font_zoom_hint: bytes(&o.appearance.font_zoom_hint),
                    ligature_sample: bytes(&o.appearance.ligature_sample),
                    sample_line_count: o.appearance.sample_lines.len(),
                },
                config_preview_line_count: o.config_preview_lines.len(),
                nav: MingaOnboardingNav {
                    can_back: o.nav.can_back,
                    can_next: o.nav.can_next,
                    next_label: bytes(&o.nav.next_label),
                    next_key: bytes(&o.nav.next_key),
                    back_label: bytes(&o.nav.back_label),
                    back_key: bytes(&o.nav.back_key),
                    skip_label: bytes(&o.nav.skip_label),
                    skip_key: bytes(&o.nav.skip_key),
                    footer_move_key: bytes(&o.nav.footer_move_key),
                    footer_move_label: bytes(&o.nav.footer_move_label),
                    footer_next_key: bytes(&o.nav.footer_next_key),
                    footer_next_label: bytes(&o.nav.footer_next_label),
                },
                ai: MingaOnboardingAiSection {
                    plugin_count: o.ai.plugins.len(),
                    apple_intelligence: MingaOnboardingAppleIntelligence {
                        visible: o.ai.apple_intelligence.visible,
                        status: o.ai.apple_intelligence.status.to_wire(),
                        reason: bytes(&o.ai.apple_intelligence.reason),
                        selected: o.ai.apple_intelligence.selected,
                        can_toggle: o.ai.apple_intelligence.can_toggle,
                        source_label: bytes(&o.ai.apple_intelligence.source_label),
                        label: bytes(&o.ai.apple_intelligence.label),
                    },
                    oauth: MingaOnboardingOAuthState {
                        status: o.ai.oauth.status.to_wire(),
                        error: bytes(&o.ai.oauth.error),
                        status_label: bytes(&o.ai.oauth.status_label),
                        action_label: bytes(&o.ai.oauth.action_label),
                    },
                    api_key_provider_count: o.ai.api_key_providers.len(),
                    saved_api_key_count: o.ai.saved_api_keys.len(),
                    gateway: MingaOnboardingGateway {
                        expanded: o.ai.gateway.expanded,
                        has_existing: o.ai.gateway.has_existing,
                        existing_guidance: bytes(&o.ai.gateway.existing_guidance),
                        name: bytes(&o.ai.gateway.name),
                        base_url: bytes(&o.ai.gateway.base_url),
                        has_token: o.ai.gateway.has_token,
                        verify_status: o.ai.gateway.verify_status.to_wire(),
                        verify_error: bytes(&o.ai.gateway.verify_error),
                        validation_error: bytes(&o.ai.gateway.validation_error),
                        discovered_model_count: o.ai.gateway.discovered_models.len(),
                        manual_model_count: o.ai.gateway.manual_models.len(),
                        can_verify: o.ai.gateway.can_verify,
                        has_draft: o.ai.gateway.has_draft,
                    },
                    credentials_note: bytes(&o.ai.credentials_note),
                    config_preview_footnote: bytes(&o.ai.config_preview_footnote),
                },
                finish: MingaOnboardingFinishResult {
                    phase: o.finish.phase.to_wire(),
                    apply_outcome: o.finish.apply_outcome.to_wire(),
                    status_text: bytes(&o.finish.status_text),
                    recovery_text: bytes(&o.finish.recovery_text),
                    restart_summary: bytes(&o.finish.restart_summary),
                    can_retry: o.finish.can_retry,
                    can_open_home: o.finish.can_open_home,
                    can_continue_to_home: o.finish.can_continue_to_home,
                },
                integrations: MingaOnboardingIntegrationsSection {
                    mcp_mode: o.integrations.mcp_mode.to_wire(),
                    mcp_summary: bytes(&o.integrations.mcp_summary),
                    harness_count: o.integrations.harnesses.len(),
                    remote_host_count: o.integrations.remote_hosts.len(),
                    remote_draft: bytes(&o.integrations.remote_draft),
                    can_add_remote: o.integrations.can_add_remote,
                    remote_error: bytes(&o.integrations.remote_error),
                },
                extras: MingaOnboardingExtrasSection {
                    install_cli: o.extras.install_cli,
                    cli_already_installed: o.extras.cli_already_installed,
                    cli_status_note: bytes(&o.extras.cli_status_note),
                    approval_mode: o.extras.approval_mode.to_wire(),
                    sandbox_enabled: o.extras.sandbox_enabled,
                    sandbox_available: o.extras.sandbox_available,
                    sandbox_status_note: bytes(&o.extras.sandbox_status_note),
                    sandbox_tooltip: bytes(&o.extras.sandbox_tooltip),
                    extension_source: o.extras.extension_source.to_wire(),
                    extension_count: o.extras.extensions.len(),
                    finish_task_count: o.extras.finish_tasks.len(),
                },
            })
        })
    }
}

/// Writes onboarding step `index`. Returns false when hidden or out of bounds.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_step(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingStep,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let s = onboarding(c)?.steps.get(index)?;
            Some(MingaOnboardingStep {
                id: bytes(&s.id),
                label: bytes(&s.label),
                subtitle: bytes(&s.subtitle),
                completed: s.completed,
            })
        })
    }
}

/// Writes editing-model option `index` from onboarding Step 1.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_model_option(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingEditingModelOption,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let opt = onboarding(c)?.keys.options.get(index)?;
            Some(MingaOnboardingEditingModelOption {
                id: opt.id.to_wire(),
                title: bytes(&opt.title),
                badge: bytes(&opt.badge),
                description: bytes(&opt.description),
                selected: opt.selected,
                hint_count: opt.hints.len(),
            })
        })
    }
}

/// Writes key hint `hint_index` for editing-model option `option_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_model_option_hint(
    snapshot: *const MingaChromeSnapshot,
    option_index: usize,
    hint_index: usize,
    out: *mut MingaOnboardingKeyHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let h = onboarding(c)?
                .keys
                .options
                .get(option_index)?
                .hints
                .get(hint_index)?;
            Some(MingaOnboardingKeyHint {
                key: bytes(&h.key),
                label: bytes(&h.label),
                tone: h.tone.to_wire(),
            })
        })
    }
}

/// Writes live workflow preview row `index` from onboarding Step 1.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_preview_row(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingPreviewRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let r = onboarding(c)?.keys.preview_rows.get(index)?;
            Some(MingaOnboardingPreviewRow {
                description: bytes(&r.description),
                key: bytes(&r.key),
            })
        })
    }
}

/// Writes palette item `index` from onboarding Step 1.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_palette_item(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingPaletteItem,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let item = onboarding(c)?.keys.palette_items.get(index)?;
            Some(MingaOnboardingPaletteItem {
                label: bytes(&item.label),
                key: bytes(&item.key),
                muted: item.muted,
            })
        })
    }
}

/// Writes theme option `index` from onboarding Step 2.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_theme_option(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingThemeOption,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let opt = onboarding(c)?.appearance.theme_options.get(index)?;
            Some(MingaOnboardingThemeOption {
                id: bytes(&opt.id),
                label: bytes(&opt.label),
                description: bytes(&opt.description),
                selected: opt.selected,
            })
        })
    }
}

/// Writes font option `index` from onboarding Step 2.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_font_option(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingFontOption,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let opt = onboarding(c)?.appearance.font_options.get(index)?;
            Some(MingaOnboardingFontOption {
                name: bytes(&opt.name),
                bundled: opt.bundled,
                installed: opt.installed,
                selected: opt.selected,
            })
        })
    }
}

/// Writes Step 2 sample code line `index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_sample_line(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingConfigPreviewLine,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let line = onboarding(c)?.appearance.sample_lines.get(index)?;
            Some(MingaOnboardingConfigPreviewLine {
                line_number: line.line_number,
                is_active_step: line.is_active_step,
                twist_kind: line.twist_kind.to_wire(),
                token_count: line.tokens.len(),
            })
        })
    }
}

/// Writes token `token_index` of Step 2 sample code line `line_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_sample_line_token(
    snapshot: *const MingaChromeSnapshot,
    line_index: usize,
    token_index: usize,
    out: *mut MingaOnboardingToken,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let tok = onboarding(c)?
                .appearance
                .sample_lines
                .get(line_index)?
                .tokens
                .get(token_index)?;
            Some(MingaOnboardingToken {
                text: bytes(&tok.text),
                tone: tok.tone.to_wire(),
            })
        })
    }
}

/// Writes config preview line `index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_config_line(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingConfigPreviewLine,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let line = onboarding(c)?.config_preview_lines.get(index)?;
            Some(MingaOnboardingConfigPreviewLine {
                line_number: line.line_number,
                is_active_step: line.is_active_step,
                twist_kind: line.twist_kind.to_wire(),
                token_count: line.tokens.len(),
            })
        })
    }
}

/// Writes token `token_index` of config preview line `line_index`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_config_line_token(
    snapshot: *const MingaChromeSnapshot,
    line_index: usize,
    token_index: usize,
    out: *mut MingaOnboardingToken,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let tok = onboarding(c)?
                .config_preview_lines
                .get(line_index)?
                .tokens
                .get(token_index)?;
            Some(MingaOnboardingToken {
                text: bytes(&tok.text),
                tone: tok.tone.to_wire(),
            })
        })
    }
}

/// Writes curated AI plugin `index` from onboarding Step 3.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_ai_plugin(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingAiPlugin,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let p = onboarding(c)?.ai.plugins.get(index)?;
            Some(MingaOnboardingAiPlugin {
                id: bytes(&p.id),
                name: bytes(&p.name),
                description: bytes(&p.description),
                cli_name: bytes(&p.cli_name),
                cli_status: p.cli_status.to_wire(),
                cli_status_text: bytes(&p.cli_status_text),
                install_guidance: bytes(&p.install_guidance),
                selected: p.selected,
                restart_hint: bytes(&p.restart_hint),
            })
        })
    }
}

/// Writes Direct API key provider `index` from onboarding Step 3.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_api_key_provider(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingApiKeyProvider,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let p = onboarding(c)?.ai.api_key_providers.get(index)?;
            Some(MingaOnboardingApiKeyProvider {
                id: bytes(&p.id),
                label: bytes(&p.label),
                placeholder: bytes(&p.placeholder),
            })
        })
    }
}

/// Writes BEAM-masked saved Direct API key `index` from onboarding Step 3.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_saved_api_key(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingSavedApiKey,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let k = onboarding(c)?.ai.saved_api_keys.get(index)?;
            Some(MingaOnboardingSavedApiKey {
                provider_id: bytes(&k.provider_id),
                provider_label: bytes(&k.provider_label),
                masked_value: bytes(&k.masked_value),
            })
        })
    }
}

/// Writes discovered gateway model `index` from onboarding Step 3.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_gateway_discovered_model(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingGatewayModel,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let m = onboarding(c)?.ai.gateway.discovered_models.get(index)?;
            Some(MingaOnboardingGatewayModel {
                id: bytes(&m.id),
                selected: m.selected,
                tools: m.tools,
                context_window: m.context_window,
                max_output: m.max_output,
            })
        })
    }
}

/// Writes manual gateway model `index` from onboarding Step 3.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_gateway_manual_model(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingGatewayModel,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let m = onboarding(c)?.ai.gateway.manual_models.get(index)?;
            Some(MingaOnboardingGatewayModel {
                id: bytes(&m.id),
                selected: m.selected,
                tools: m.tools,
                context_window: m.context_window,
                max_output: m.max_output,
            })
        })
    }
}

/// Writes MCP harness `index` from onboarding Step 4.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_mcp_harness(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingMcpHarness,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let h = onboarding(c)?.integrations.harnesses.get(index)?;
            Some(MingaOnboardingMcpHarness {
                id: bytes(&h.id),
                label: bytes(&h.label),
                detected: h.detected,
                selectable: h.selectable,
                selected: h.selected,
                install_hint: bytes(&h.install_hint),
                result: h.result.to_wire(),
                result_detail: bytes(&h.result_detail),
            })
        })
    }
}

/// Writes remote SSH host `index` from onboarding Step 4.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_remote_host(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingRemoteHost,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let r = onboarding(c)?.integrations.remote_hosts.get(index)?;
            Some(MingaOnboardingRemoteHost {
                id: bytes(&r.id),
                display: bytes(&r.display),
                host: bytes(&r.host),
                user: bytes(&r.user),
                has_port: r.has_port,
                port: r.port,
            })
        })
    }
}

/// Writes optional editor extension `index` from onboarding Step 5.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_extension(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingExtensionOption,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let e = onboarding(c)?.extras.extensions.get(index)?;
            Some(MingaOnboardingExtensionOption {
                id: bytes(&e.id),
                label: bytes(&e.label),
                recommended: e.recommended,
                selected: e.selected,
                supports_hex: e.supports_hex,
                supported_sources_note: bytes(&e.supported_sources_note),
            })
        })
    }
}

/// Writes `ON FINISH` checklist task `index` from onboarding Step 5.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_onboarding_finish_task(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaOnboardingFinishTask,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let t = onboarding(c)?.extras.finish_tasks.get(index)?;
            Some(MingaOnboardingFinishTask {
                id: bytes(&t.id),
                label: bytes(&t.label),
                status: t.status.to_wire(),
                detail: bytes(&t.detail),
            })
        })
    }
}

/// Whether both hold the very onboarding command one frame sent, hidden or not. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_onboarding(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_onboarding_command) }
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
