//! The keyboard overlays of a [`MingaChromeSnapshot`]: which-key, the minibuffer, the act menu, and the picker with its selection and preview.
//!
//! Each surface has a header accessor that writes its scalars and child counts, indexed child accessors for its rows, and a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use minga_frontend_core::Chrome;
use minga_wire::generated::messages::{
    ActMenuRow, GuiActMenu, KeyHint, PickerGroupNotice, PickerItem, PickerItemColumns,
    WhichKeyCrumb, WhichKeyHint, WhichKeyPanelEntry,
};
use minga_wire::hand::gui_which_key::{Crumb, Entry, Hint, WhichKeyPanel};

use super::{MingaBytes, MingaChromeSnapshot, snapshot_chrome};

pub(super) const NO_BYTES: MingaBytes = MingaBytes {
    ptr: ptr::null(),
    len: 0,
};

pub(super) fn bytes(value: &[u8]) -> MingaBytes {
    MingaBytes {
        ptr: value.as_ptr(),
        len: value.len(),
    }
}

/// Writes `value` to `out` when both are present. Returns whether it wrote.
///
/// # Safety
/// `out` must be writable or NULL.
unsafe fn write<T>(out: *mut T, value: Option<T>) -> bool {
    match value {
        Some(value) if !out.is_null() => {
            // SAFETY: `out` was checked non-null and the caller guarantees it is writable.
            unsafe { out.write(value) };
            true
        }
        _ => false,
    }
}

/// Reads `snapshot`'s chrome through `read` and writes the result to `out`, behind the FFI panic guard.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
pub(super) unsafe fn read_into<T>(
    snapshot: *const MingaChromeSnapshot,
    out: *mut T,
    read: impl FnOnce(&Chrome) -> Option<T>,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live snapshot or NULL.
        let value = unsafe { snapshot_chrome(snapshot) }.and_then(read);
        // SAFETY: the caller guarantees `out` is writable or NULL.
        unsafe { write(out, value) }
    }))
    .unwrap_or(false)
}

/// Compares two snapshots with `same`; a NULL `previous` stands for the empty chrome before any frame.
///
/// # Safety
/// Both must be live snapshots or NULL.
pub(super) unsafe fn same(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
    same: impl FnOnce(&Chrome, &Chrome) -> bool,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees live snapshots or NULL.
        let (Some(current), previous) = (unsafe { snapshot_chrome(snapshot) }, unsafe {
            snapshot_chrome(previous)
        }) else {
            return false;
        };
        same(current, previous.unwrap_or(&Chrome::default()))
    }))
    .unwrap_or(false)
}

// --- Which-key ---

/// The open which-key panel. The BEAM sends it twice, as `gui_which_key` (0x72) and as `gui_which_key_panel` (0xB8), which adds each entry's icon; the panel wins when both are held.
enum WhichKeyView<'a> {
    Panel(&'a minga_wire::generated::messages::GuiWhichKeyPanel),
    Legacy(&'a WhichKeyPanel),
}

fn which_key(chrome: &Chrome) -> Option<WhichKeyView<'_>> {
    match (chrome.which_key_panel(), chrome.which_key()) {
        (Some(panel), _) => Some(WhichKeyView::Panel(panel)),
        (None, Some(legacy)) => Some(WhichKeyView::Legacy(legacy)),
        (None, None) => None,
    }
}

/// The open which-key panel's header.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaWhichKey {
    pub path: MingaBytes,
    pub count: MingaBytes,
    pub count_tone: u8,
    pub crumb_count: usize,
    pub hint_count: usize,
    pub entry_count: usize,
}

impl Default for MingaWhichKey {
    fn default() -> Self {
        Self {
            path: NO_BYTES,
            count: NO_BYTES,
            count_tone: 0,
            crumb_count: 0,
            hint_count: 0,
            entry_count: 0,
        }
    }
}

/// One breadcrumb part of the which-key panel.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaWhichKeyCrumb {
    pub key: MingaBytes,
    pub label: MingaBytes,
    pub path: MingaBytes,
}

impl Default for MingaWhichKeyCrumb {
    fn default() -> Self {
        Self {
            key: NO_BYTES,
            label: NO_BYTES,
            path: NO_BYTES,
        }
    }
}

/// A key the which-key panel itself answers.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaWhichKeyHint {
    pub key: MingaBytes,
    pub label: MingaBytes,
}

impl Default for MingaWhichKeyHint {
    fn default() -> Self {
        Self {
            key: NO_BYTES,
            label: NO_BYTES,
        }
    }
}

/// One which-key row. `icon` is empty when only `gui_which_key` was sent.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaWhichKeyEntry {
    pub kind: u8,
    pub key: MingaBytes,
    pub codepoint: u32,
    pub modifiers: u8,
    pub label: MingaBytes,
    pub section: MingaBytes,
    pub count: MingaBytes,
    pub count_tone: u8,
    pub platform_key: MingaBytes,
    pub icon: MingaBytes,
}

impl Default for MingaWhichKeyEntry {
    fn default() -> Self {
        Self {
            kind: 0,
            key: NO_BYTES,
            codepoint: 0,
            modifiers: 0,
            label: NO_BYTES,
            section: NO_BYTES,
            count: NO_BYTES,
            count_tone: 0,
            platform_key: NO_BYTES,
            icon: NO_BYTES,
        }
    }
}

fn which_key_header(view: WhichKeyView<'_>) -> MingaWhichKey {
    match view {
        WhichKeyView::Panel(p) => MingaWhichKey {
            path: bytes(&p.path),
            count: bytes(&p.count),
            count_tone: p.count_tone,
            crumb_count: p.crumbs.len(),
            hint_count: p.hints.len(),
            entry_count: p.entries.len(),
        },
        WhichKeyView::Legacy(p) => MingaWhichKey {
            path: bytes(&p.path),
            count: bytes(&p.count),
            count_tone: p.count_tone,
            crumb_count: p.crumbs.len(),
            hint_count: p.hints.len(),
            entry_count: p.entries.len(),
        },
    }
}

fn panel_crumb(c: &WhichKeyCrumb) -> MingaWhichKeyCrumb {
    MingaWhichKeyCrumb {
        key: bytes(&c.key),
        label: bytes(&c.label),
        path: bytes(&c.path),
    }
}

fn legacy_crumb(c: &Crumb) -> MingaWhichKeyCrumb {
    MingaWhichKeyCrumb {
        key: bytes(&c.key),
        label: bytes(&c.label),
        path: bytes(&c.path),
    }
}

fn panel_hint(h: &WhichKeyHint) -> MingaWhichKeyHint {
    MingaWhichKeyHint {
        key: bytes(&h.key),
        label: bytes(&h.label),
    }
}

fn legacy_hint(h: &Hint) -> MingaWhichKeyHint {
    MingaWhichKeyHint {
        key: bytes(&h.key),
        label: bytes(&h.label),
    }
}

fn panel_entry(e: &WhichKeyPanelEntry) -> MingaWhichKeyEntry {
    MingaWhichKeyEntry {
        kind: e.kind,
        key: bytes(&e.key),
        codepoint: e.codepoint,
        modifiers: e.modifiers,
        label: bytes(&e.label),
        section: bytes(&e.section),
        count: bytes(&e.count),
        count_tone: e.count_tone,
        platform_key: bytes(&e.platform_key),
        icon: bytes(&e.icon),
    }
}

fn legacy_entry(e: &Entry) -> MingaWhichKeyEntry {
    MingaWhichKeyEntry {
        kind: e.kind.to_wire(),
        key: bytes(&e.key),
        codepoint: e.codepoint,
        modifiers: e.modifiers,
        label: bytes(&e.label),
        section: bytes(&e.section),
        count: bytes(&e.count),
        count_tone: e.count_tone,
        platform_key: bytes(&e.platform_key),
        icon: NO_BYTES,
    }
}

/// Writes the open which-key panel's header. Returns false when it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_which_key(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaWhichKey,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { read_into(snapshot, out, |c| which_key(c).map(which_key_header)) }
}

/// Writes breadcrumb part `index`. Returns false when the panel is hidden or has no such part.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_which_key_crumb(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaWhichKeyCrumb,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| match which_key(c)? {
            WhichKeyView::Panel(p) => p.crumbs.get(index).map(panel_crumb),
            WhichKeyView::Legacy(p) => p.crumbs.get(index).map(legacy_crumb),
        })
    }
}

/// Writes hint `index`. Returns false when the panel is hidden or has no such hint.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_which_key_hint(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaWhichKeyHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| match which_key(c)? {
            WhichKeyView::Panel(p) => p.hints.get(index).map(panel_hint),
            WhichKeyView::Legacy(p) => p.hints.get(index).map(legacy_hint),
        })
    }
}

/// Writes entry `index`. Returns false when the panel is hidden or has no such entry.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_which_key_entry(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaWhichKeyEntry,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| match which_key(c)? {
            WhichKeyView::Panel(p) => p.entries.get(index).map(panel_entry),
            WhichKeyView::Legacy(p) => p.entries.get(index).map(legacy_entry),
        })
    }
}

/// Whether `snapshot` holds the very which-key commands `previous` holds. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_which_key(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_which_key_command) }
}

// --- Minibuffer ---

/// The open minibuffer's header.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaMinibuffer {
    pub mode: u8,
    pub cursor_pos: u16,
    pub prompt: MingaBytes,
    pub input: MingaBytes,
    pub context: MingaBytes,
    pub selected_index: u16,
    pub total_candidates: u16,
    pub candidate_count: usize,
    pub generation: u32,
}

impl Default for MingaMinibuffer {
    fn default() -> Self {
        Self {
            mode: 0,
            cursor_pos: 0,
            prompt: NO_BYTES,
            input: NO_BYTES,
            context: NO_BYTES,
            selected_index: 0,
            total_candidates: 0,
            candidate_count: 0,
            generation: 0,
        }
    }
}

/// One minibuffer candidate. `match_positions` borrows `match_position_count` u16 values.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaMinibufferCandidate {
    pub match_score: u8,
    pub label: MingaBytes,
    pub description: MingaBytes,
    pub annotation: MingaBytes,
    pub match_positions: *const u16,
    pub match_position_count: usize,
    pub id: MingaBytes,
}

impl Default for MingaMinibufferCandidate {
    fn default() -> Self {
        Self {
            match_score: 0,
            label: NO_BYTES,
            description: NO_BYTES,
            annotation: NO_BYTES,
            match_positions: ptr::null(),
            match_position_count: 0,
            id: NO_BYTES,
        }
    }
}

/// Writes the open minibuffer's header. Returns false when it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_minibuffer(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaMinibuffer,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let m = c.minibuffer()?;
            Some(MingaMinibuffer {
                mode: m.mode.to_wire(),
                cursor_pos: m.cursor_pos,
                prompt: bytes(&m.prompt),
                input: bytes(&m.input),
                context: bytes(&m.context),
                selected_index: m.selected_index,
                total_candidates: m.total_candidates,
                candidate_count: m.candidates.len(),
                generation: m.generation,
            })
        })
    }
}

/// Writes candidate `index` with its id. Returns false when the minibuffer is hidden or has no such candidate.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_minibuffer_candidate(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaMinibufferCandidate,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let m = c.minibuffer()?;
            let candidate = m.candidates.get(index)?;
            Some(MingaMinibufferCandidate {
                match_score: candidate.match_score,
                label: bytes(&candidate.label),
                description: bytes(&candidate.description),
                annotation: bytes(&candidate.annotation),
                match_positions: candidate.match_positions.as_ptr(),
                match_position_count: candidate.match_positions.len(),
                id: m.candidate_ids.get(index).map_or(NO_BYTES, |id| bytes(id)),
            })
        })
    }
}

/// Whether `snapshot` holds the very minibuffer command `previous` holds. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_minibuffer(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_minibuffer_command) }
}

// --- Act menu ---

/// The open act menu's header.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaActMenu {
    pub offer_id: u64,
    pub role: u8,
    pub bound_keys: bool,
    pub anchor_row: u16,
    pub anchor_column: u16,
    pub selected: u16,
    pub title: MingaBytes,
    pub query: MingaBytes,
    pub lead_count: usize,
    pub row_count: usize,
}

impl Default for MingaActMenu {
    fn default() -> Self {
        Self {
            offer_id: 0,
            role: 0,
            bound_keys: false,
            anchor_row: 0,
            anchor_column: 0,
            selected: 0,
            title: NO_BYTES,
            query: NO_BYTES,
            lead_count: 0,
            row_count: 0,
        }
    }
}

/// One act menu row.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaActMenuRow {
    pub id: u16,
    pub key: MingaBytes,
    pub label: MingaBytes,
    pub hint: MingaBytes,
    pub detail: MingaBytes,
    pub section: MingaBytes,
    pub destructive: bool,
}

impl Default for MingaActMenuRow {
    fn default() -> Self {
        Self {
            id: 0,
            key: NO_BYTES,
            label: NO_BYTES,
            hint: NO_BYTES,
            detail: NO_BYTES,
            section: NO_BYTES,
            destructive: false,
        }
    }
}

fn act_menu(chrome: &Chrome) -> Option<&GuiActMenu> {
    chrome.act_menu().filter(|m| m.visible != 0)
}

fn act_menu_row(row: &ActMenuRow) -> MingaActMenuRow {
    MingaActMenuRow {
        id: row.id,
        key: bytes(&row.key),
        label: bytes(&row.label),
        hint: bytes(&row.hint),
        detail: bytes(&row.detail),
        section: bytes(&row.section),
        destructive: row.destructive != 0,
    }
}

/// Writes the open act menu's header. Returns false when it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_act_menu(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaActMenu,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let m = act_menu(c)?;
            Some(MingaActMenu {
                offer_id: m.offer_id,
                role: m.role,
                bound_keys: m.bound_keys != 0,
                anchor_row: m.anchor_row,
                anchor_column: m.anchor_column,
                selected: m.selected,
                title: bytes(&m.title),
                query: bytes(&m.query),
                lead_count: m.lead.len(),
                row_count: m.rows.len(),
            })
        })
    }
}

/// Writes row `index` of the lead rows (`lead`) or of the other rows. Returns false when the menu is hidden or has no such row.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_act_menu_row(
    snapshot: *const MingaChromeSnapshot,
    lead: bool,
    index: usize,
    out: *mut MingaActMenuRow,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let m = act_menu(c)?;
            let rows = if lead { &m.lead } else { &m.rows };
            rows.get(index).map(act_menu_row)
        })
    }
}

/// Whether `snapshot` holds the very act menu command `previous` holds. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_act_menu(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_act_menu_command) }
}

// --- Picker ---

/// The open picker's header, query, mode prefix, load status and flags. `selected_index` and `selected_item_id` include any selection merged since the picker command.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaPicker {
    pub selected_index: u16,
    pub filtered_count: u16,
    pub total_count: u16,
    pub has_preview: bool,
    pub title: MingaBytes,
    pub activation_generation: u32,
    pub list_revision: u32,
    pub presentation: u8,
    pub query: MingaBytes,
    pub query_generation: u32,
    pub acknowledged_query_edit_seq: u32,
    pub mode_prefix: MingaBytes,
    pub load_status: u8,
    pub load_message: MingaBytes,
    pub has_empty: bool,
    pub list_keys: bool,
    pub enter_selects: bool,
    pub item_count: usize,
    pub key_count: usize,
    pub hint_count: usize,
    pub selected_item_id: u32,
    pub row_layout: u8,
    pub label_style: u8,
    pub placeholder: MingaBytes,
    pub item_column_count: usize,
    pub group_notice_count: usize,
}

impl Default for MingaPicker {
    fn default() -> Self {
        Self {
            selected_index: 0,
            filtered_count: 0,
            total_count: 0,
            has_preview: false,
            title: NO_BYTES,
            activation_generation: 0,
            list_revision: 0,
            presentation: 0,
            query: NO_BYTES,
            query_generation: 0,
            acknowledged_query_edit_seq: 0,
            mode_prefix: NO_BYTES,
            load_status: 0,
            load_message: NO_BYTES,
            has_empty: false,
            list_keys: false,
            enter_selects: false,
            item_count: 0,
            key_count: 0,
            hint_count: 0,
            selected_item_id: 0,
            row_layout: 0,
            label_style: 0,
            placeholder: NO_BYTES,
            item_column_count: 0,
            group_notice_count: 0,
        }
    }
}

/// One picker row. `match_positions` borrows `match_position_count` u16 values.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaPickerItem {
    pub icon_color: u32,
    pub flags: u8,
    pub label: MingaBytes,
    pub description: MingaBytes,
    pub annotation: MingaBytes,
    pub match_positions: *const u16,
    pub match_position_count: usize,
    pub activation_id: u32,
    pub status: MingaBytes,
    pub status_tone: u8,
    pub group: MingaBytes,
    pub subgroup: MingaBytes,
}

impl Default for MingaPickerItem {
    fn default() -> Self {
        Self {
            icon_color: 0,
            flags: 0,
            label: NO_BYTES,
            description: NO_BYTES,
            annotation: NO_BYTES,
            match_positions: ptr::null(),
            match_position_count: 0,
            activation_id: 0,
            status: NO_BYTES,
            status_tone: 0,
            group: NO_BYTES,
            subgroup: NO_BYTES,
        }
    }
}

/// One key the BEAM resolved in the picker's scope, with the local preview it allows (`picker_key_preview`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaPickerKey {
    pub codepoint: u32,
    pub modifiers: u8,
    pub preview: u8,
}

/// One key hint of a list footer.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaKeyHint {
    pub keys: MingaBytes,
    pub word: MingaBytes,
}

impl Default for MingaKeyHint {
    fn default() -> Self {
        Self {
            keys: NO_BYTES,
            word: NO_BYTES,
        }
    }
}

/// The picker's empty state: what happened, why, and its actions.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaEmptyList {
    pub glyph: MingaBytes,
    pub title: MingaBytes,
    pub why: MingaBytes,
    pub selected: u8,
    pub action_count: usize,
}

impl Default for MingaEmptyList {
    fn default() -> Self {
        Self {
            glyph: NO_BYTES,
            title: NO_BYTES,
            why: NO_BYTES,
            selected: 0,
            action_count: 0,
        }
    }
}

/// One action of an empty state.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaEmptyListAction {
    pub id: MingaBytes,
    pub key: MingaBytes,
    pub label: MingaBytes,
}

impl Default for MingaEmptyListAction {
    fn default() -> Self {
        Self {
            id: NO_BYTES,
            key: NO_BYTES,
            label: NO_BYTES,
        }
    }
}

/// One picker row's optional comparable detail columns keyed by 0-based `item_index` (section 0x0C).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaPickerItemColumns {
    pub item_index: u16,
    pub primary: MingaBytes,
    pub secondary: MingaBytes,
    pub tertiary: MingaBytes,
}

impl Default for MingaPickerItemColumns {
    fn default() -> Self {
        Self {
            item_index: 0,
            primary: NO_BYTES,
            secondary: NO_BYTES,
            tertiary: NO_BYTES,
        }
    }
}

/// One non-selectable group notice shown under a matching group header (section 0x0D).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaPickerGroupNotice {
    pub group: MingaBytes,
    pub status: MingaBytes,
    pub status_tone: u8,
    pub message: MingaBytes,
}

impl Default for MingaPickerGroupNotice {
    fn default() -> Self {
        Self {
            group: NO_BYTES,
            status: NO_BYTES,
            status_tone: 0,
            message: NO_BYTES,
        }
    }
}

fn picker_item(item: &PickerItem) -> MingaPickerItem {
    MingaPickerItem {
        icon_color: item.icon_color,
        flags: item.flags,
        label: bytes(&item.label),
        description: bytes(&item.description),
        annotation: bytes(&item.annotation),
        match_positions: item.match_positions.as_ptr(),
        match_position_count: item.match_positions.len(),
        activation_id: item.activation_id,
        status: bytes(&item.status),
        status_tone: item.status_tone.to_wire(),
        group: bytes(&item.group),
        subgroup: bytes(&item.subgroup),
    }
}

fn key_hint(hint: &KeyHint) -> MingaKeyHint {
    MingaKeyHint {
        keys: bytes(&hint.keys),
        word: bytes(&hint.word),
    }
}

/// Writes the open picker. Returns false when it is closed.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaPicker,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let p = c.picker()?;
            Some(MingaPicker {
                selected_index: p.header.selected_index,
                filtered_count: p.header.filtered_count,
                total_count: p.header.total_count,
                has_preview: p.header.has_preview != 0,
                title: bytes(&p.header.title),
                activation_generation: p.header.activation_generation,
                list_revision: p.header.list_revision,
                presentation: p.header.presentation,
                query: bytes(&p.query.text),
                query_generation: p.query.generation,
                acknowledged_query_edit_seq: p.query.acknowledged_edit_seq,
                mode_prefix: bytes(&p.mode_prefix),
                load_status: p.load_status.status,
                load_message: bytes(&p.load_status.message),
                has_empty: p.empty.is_some(),
                list_keys: p.empty.as_ref().is_some_and(|e| e.list_keys != 0),
                enter_selects: p.enter_selects,
                item_count: p.items.len(),
                key_count: p.keys.len(),
                hint_count: p.hints.len(),
                selected_item_id: p.selected_item_id,
                row_layout: p.row_layout.to_wire(),
                label_style: p.label_style.to_wire(),
                placeholder: bytes(&p.placeholder),
                item_column_count: p.item_columns.len(),
                group_notice_count: p.group_notices.len(),
            })
        })
    }
}

/// Writes picker row `index`. Returns false when the picker is closed or has no such row.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_item(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaPickerItem,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.picker()?.items.get(index).map(picker_item)
        })
    }
}

fn picker_item_columns(entry: &PickerItemColumns) -> MingaPickerItemColumns {
    MingaPickerItemColumns {
        item_index: entry.item_index,
        primary: bytes(&entry.primary),
        secondary: bytes(&entry.secondary),
        tertiary: bytes(&entry.tertiary),
    }
}

fn picker_group_notice(notice: &PickerGroupNotice) -> MingaPickerGroupNotice {
    MingaPickerGroupNotice {
        group: bytes(&notice.group),
        status: bytes(&notice.status),
        status_tone: notice.status_tone.to_wire(),
        message: bytes(&notice.message),
    }
}

/// Writes picker item column entry `index`. Returns false when the picker is closed or has no such entry.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_item_columns(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaPickerItemColumns,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.picker()?.item_columns.get(index).map(picker_item_columns)
        })
    }
}

/// Writes picker group notice `index`. Returns false when the picker is closed or has no such notice.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_group_notice(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaPickerGroupNotice,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.picker()?
                .group_notices
                .get(index)
                .map(picker_group_notice)
        })
    }
}

/// Writes picker key `index`. Returns false when the picker is closed or has no such key.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_key(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaPickerKey,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.picker()?.keys.get(index).map(|k| MingaPickerKey {
                codepoint: k.codepoint,
                modifiers: k.modifiers,
                preview: k.preview.to_wire(),
            })
        })
    }
}

/// Writes picker footer hint `index` (the hints section, or the empty state's). Returns false when the picker is closed or has no such hint.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_hint(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaKeyHint,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.picker()?.hints.get(index).map(key_hint)
        })
    }
}

/// Writes the picker's empty state. Returns false when the picker is closed or offers results.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_empty(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaEmptyList,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let e = &c.picker()?.empty.as_ref()?.empty;
            Some(MingaEmptyList {
                glyph: bytes(&e.glyph),
                title: bytes(&e.title),
                why: bytes(&e.why),
                selected: e.selected,
                action_count: e.actions.len(),
            })
        })
    }
}

/// Writes empty-state action `index`. Returns false when there is no such action.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_empty_action(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaEmptyListAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let action = c.picker()?.empty.as_ref()?.empty.actions.get(index)?;
            Some(MingaEmptyListAction {
                id: bytes(&action.id),
                key: bytes(&action.key),
                label: bytes(&action.label),
            })
        })
    }
}

/// Whether `snapshot` holds the picker of the very `gui_picker` command `previous` holds; a selection merged since does not count. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_picker(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_picker_command) }
}

/// Writes the `gui_picker_selection` sent since the last picker command, as sent. Returns false when none was.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; the outputs must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_selection(
    snapshot: *const MingaChromeSnapshot,
    out_generation: *mut u32,
    out_selected_item_id: *mut u32,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if out_generation.is_null() || out_selected_item_id.is_null() {
            return false;
        }
        // SAFETY: the caller guarantees a live snapshot or NULL.
        let Some(selection) =
            unsafe { snapshot_chrome(snapshot) }.and_then(Chrome::picker_selection)
        else {
            return false;
        };
        // SAFETY: both outputs were checked non-null.
        unsafe {
            out_generation.write(selection.activation_generation);
            out_selected_item_id.write(selection.selected_item_id);
        }
        true
    }))
    .unwrap_or(false)
}

/// Whether `snapshot` holds the very selection command `previous` holds. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_picker_selection(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_picker_selection_command) }
}

// --- Picker preview ---

/// One styled segment of a preview line. `flags` bit 0 is bold.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaPreviewSegment {
    pub fg: u32,
    pub flags: u8,
    pub text: MingaBytes,
}

impl Default for MingaPreviewSegment {
    fn default() -> Self {
        Self {
            fg: 0,
            flags: 0,
            text: NO_BYTES,
        }
    }
}

/// Writes how many lines the shown preview has. Returns false when the preview is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out_line_count` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_preview(
    snapshot: *const MingaChromeSnapshot,
    out_line_count: *mut usize,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out_line_count, |c| {
            c.picker_preview().map(<[_]>::len)
        })
    }
}

/// How many segments preview line `line` has; 0 when the preview is hidden or has no such line.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_preview_segment_count(
    snapshot: *const MingaChromeSnapshot,
    line: usize,
) -> usize {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live snapshot or NULL.
        unsafe { snapshot_chrome(snapshot) }
            .and_then(Chrome::picker_preview)
            .and_then(|lines| lines.get(line))
            .map_or(0, |l| l.segments.len())
    }))
    .unwrap_or(0)
}

/// Writes segment `segment` of preview line `line`. Returns false when there is no such segment.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_picker_preview_segment(
    snapshot: *const MingaChromeSnapshot,
    line: usize,
    segment: usize,
    out: *mut MingaPreviewSegment,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let s = c.picker_preview()?.get(line)?.segments.get(segment)?;
            Some(MingaPreviewSegment {
                fg: s.fg,
                flags: s.flags,
                text: bytes(&s.text),
            })
        })
    }
}

/// Whether `snapshot` holds the very preview command `previous` holds. NULL `previous` is the empty chrome.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_picker_preview(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_picker_preview_command) }
}
