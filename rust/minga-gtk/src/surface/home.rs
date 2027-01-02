//! The `*home*` workspace launch hub (`gui_empty_state`, `0xA5` v3; `Chrome_Home.dc.html`; `docs/design/anatomy.md`).
//!
//! Renders Outside Home (`place == 0`), Project Home (`place == 1`), and plain folder Home (`place == 2`) using the BEAM's semantic model as the single source of truth. Every click and composer action emits a typed `GuiAction` (`0x5B`, `surface_action` `0x89`, or `surface_action_payload` `0x8A` with `SURFACE_EMPTY_STATE = 192` and `SINGLETON_OFFER = 1`) through `IntentSink` with zero local state mutation.
//!
//! Responsive thresholds measure the **Home pane width** (not window width): at `840 px` and above the hub renders a `7:5` two-column grid with `20 px` gap (wrapping the 4-button Project Home strip cleanly onto two lines); below `840 px` it collapses into a single vertical stack while keeping `All sessions` pinned in the `36 px` footer of `Recent chats`.
//!
//! On Linux there are no `⌘` chords: the surface renders whatever shortcut strings the BEAM resolved from the active keymap (`SPC …` in Vim, `⌃ …` in Linux CUA), spacing stacked modifier glyphs by `2 px` in proportional sans and never introducing `⌘` glyphs in any fallback or legend.

use std::cell::{Cell, RefCell};
use std::f64::consts::{FRAC_PI_2, TAU};
use std::path::{Path, PathBuf};
use std::rc::{Rc, Weak};
use std::time::Duration;

use gtk::prelude::*;
use gtk::{cairo, gdk, gio, glib, pango};
use gtk4 as gtk;
use minga_model::design_tokens::ColorRole;
use minga_wire::hand::gui_drop_result::{DropOutcome, GuiDropResult};
use minga_wire::hand::gui_empty_state::{
    EmptyStateHome, EmptyStateItem, EmptyStateSection, GuiEmptyState, ItemKind, SectionId,
};
use minga_wire::outbound::{DropTarget, GuiAction, SINGLETON_OFFER, SURFACE_EMPTY_STATE};

use super::agent::drop::{
    ConversationDropOverlay, ConversationDropPreview, DropVerdict, DroppedCandidate,
    conversation_drop_formats, is_image_extension, preferred_raw_image_mime, read_stream_capped,
    suggested_name_from_uri, validate_raw_image_bytes,
};
use super::picker::{PickerQueryReconciler, adopted_caret_position};
use super::which_key::is_light_rgb;
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::style::{self, metrics};

/// The default item id for the pinned `All sessions` footer action.
pub const ALL_SESSIONS_ITEM_ID: &str = "action-agent_session_history";
/// The action item id for `New project`.
pub const NEW_PROJECT_ITEM_ID: &str = "action-project_new";
/// The action item id for `Add as project`.
pub const ADD_PROJECT_ITEM_ID: &str = "action-project_add";
/// Maximum UTF-8 byte length accepted by the BEAM for the Home prompt composer draft (#6126).
pub const MAX_COMPOSER_BYTES: usize = 32_768;
/// Namespace bit set on `drop_id` values emitted by the Home Hub composer (`0x4000_0000`) so `Effect::DropResult` routes cleanly without colliding with conversation or editor-pane drops.
pub const HOME_DROP_ID_MASK: u32 = 0x4000_0000;
const DROP_REFUSAL_HIDE_MS: u64 = 4_000;

/// Clamps outbound `empty_state_composer_change` text to `u16::MAX` at a UTF-8 boundary when oversized so the BEAM always receives a valid wire string and can preserve the draft with a visible notice.
pub fn outbound_composer_change_bytes(text: &str) -> (Vec<u8>, bool) {
    if text.len() <= MAX_COMPOSER_BYTES {
        return (text.as_bytes().to_vec(), false);
    }
    let max_wire = u16::MAX as usize;
    if text.len() <= max_wire {
        return (text.as_bytes().to_vec(), true);
    }
    let mut end = max_wire;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    (text.as_bytes()[..end].to_vec(), true)
}

/// Flag bits on `EmptyStateItem::flags` (`EmptyStateEncoder.item_flags/1`).
pub const FLAG_UNSAVED_RECOVERY: u8 = 0x01;
pub const FLAG_PINNED: u8 = 0x02;
pub const FLAG_MINGA_EDIT: u8 = 0x04;
pub const FLAG_IS_SCRATCH: u8 = 0x08;

/// Numeric state codes on `EmptyStateItem::state_code`.
pub const STATE_NONE: u8 = 0;
pub const STATE_NEEDS_YOU: u8 = 1;
pub const STATE_WORKING: u8 = 2;
pub const STATE_DONE: u8 = 3;

/// Subgroup values on `EmptyStateItem::group`.
pub const GROUP_NONE: u8 = 0;
pub const GROUP_ACTIVE: u8 = 1;
pub const GROUP_EARLIER: u8 = 2;

/// Provider status values on `EmptyStateHome::provider_status`.
pub const PROVIDER_NONE: u8 = 0;
pub const PROVIDER_CONNECTED: u8 = 1;
pub const PROVIDER_INSTALLING: u8 = 2;

/// Place values on `EmptyStateHome::place`.
pub const PLACE_OUTSIDE: u8 = 0;
pub const PLACE_PROJECT: u8 = 1;
pub const PLACE_FOLDER: u8 = 2;

/// Semantic icon kind values on `EmptyStateItem::icon_kind`.
pub const ICON_FILE: u8 = 1;
pub const ICON_FOLDER: u8 = 2;
pub const ICON_PROJECT: u8 = 3;
pub const ICON_CHAT: u8 = 4;
pub const ICON_ACTION: u8 = 5;
pub const ICON_ADD: u8 = 6;
pub const ICON_GIT: u8 = 7;
pub const ICON_SEARCH: u8 = 8;
pub const ICON_TREE: u8 = 9;
pub const ICON_SWITCH: u8 = 10;
pub const ICON_SESSIONS: u8 = 11;
pub const ICON_REVIEW: u8 = 12;

/// Pane-width layout mode for `*home*`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HomeLayoutMode {
    /// `pane_width >= 840 px`: 7:5 two-column grid with `20 px` gap.
    TwoColumn,
    /// `pane_width < 840 px`: single stacked column.
    Stacked,
}

/// Returns whether the Home pane should collapse to the single-column stacked layout.
pub fn is_collapsed(pane_width: i32) -> bool {
    pane_width > 0 && pane_width < metrics::home::COLLAPSE_WIDTH_PX as i32
}

/// Returns the layout mode for a given Home pane width.
pub fn layout_mode_for_width(pane_width: i32) -> HomeLayoutMode {
    if is_collapsed(pane_width) {
        HomeLayoutMode::Stacked
    } else {
        HomeLayoutMode::TwoColumn
    }
}

/// One visual token of a shortcut string.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ShortcutSegment {
    /// A proportional modifier/return cluster (`⌃`, `⇧`, `⌥`, `↩`) rendered with `2 px` spacing.
    ModifierGlyphs(Vec<char>),
    /// Plain monospaced key text (`SPC p n`, `P`, `N`, `esc`).
    Mono(String),
}

fn is_modifier_glyph(ch: char) -> bool {
    matches!(ch, '⌃' | '⇧' | '⌥' | '↩')
}

/// Splits a shortcut chord into proportional modifier glyph clusters and monospaced key text.
pub fn shortcut_segments(chord: &str) -> Vec<ShortcutSegment> {
    let mut segments = Vec::new();
    let mut mods = Vec::new();
    let mut mono = String::new();
    for ch in chord.chars() {
        if is_modifier_glyph(ch) {
            if !mono.is_empty() {
                segments.push(ShortcutSegment::Mono(std::mem::take(&mut mono)));
            }
            mods.push(ch);
        } else {
            if !mods.is_empty() {
                segments.push(ShortcutSegment::ModifierGlyphs(std::mem::take(&mut mods)));
            }
            mono.push(ch);
        }
    }
    if !mods.is_empty() {
        segments.push(ShortcutSegment::ModifierGlyphs(mods));
    }
    if !mono.is_empty() {
        segments.push(ShortcutSegment::Mono(mono));
    }
    segments
}

/// Returns true when the visible Home payload carries Linux CUA chords rather than Vim `SPC` chords.
pub fn is_cua_home(home: &EmptyStateHome) -> bool {
    let mut has_spc = false;
    let mut has_cua_mod = false;
    for section in &home.sections {
        for item in &section.items {
            let chord = decode_utf8(&item.chord);
            if chord.starts_with("SPC") {
                has_spc = true;
            }
            if chord.chars().any(is_modifier_glyph) {
                has_cua_mod = true;
            }
        }
    }
    let review_chord = decode_utf8(&home.review_shortcut);
    if review_chord.starts_with("SPC") {
        has_spc = true;
    }
    if review_chord.chars().any(is_modifier_glyph) {
        has_cua_mod = true;
    }
    !has_spc && has_cua_mod
}

/// Returns the composer inline hint key for returning to the list (`Tab / esc` in CUA, `esc` in Vim).
pub fn composer_list_hint_key(home: &EmptyStateHome) -> &'static str {
    if is_cua_home(home) {
        "Tab / esc"
    } else {
        "esc"
    }
}

/// Returns the composer submit target hint (`send to Scratch` or `send to <project>`).
pub fn composer_target_hint(home: &EmptyStateHome) -> String {
    let target = decode_utf8(&home.composer_target_label);
    if home.composer_is_scratch != 0 || target.is_empty() {
        "send to Scratch".to_string()
    } else {
        format!("send to {target}")
    }
}

/// Clamps composer input height to `2..=6` lines (`58..=142 px`) before internal scrolling.
pub fn composer_height_for_lines(line_count: usize) -> i32 {
    let clamped = (line_count as u32).clamp(
        metrics::home::COMPOSER_MIN_LINES,
        metrics::home::COMPOSER_MAX_LINES,
    );
    let extra = clamped - metrics::home::COMPOSER_MIN_LINES;
    let height =
        metrics::home::COMPOSER_MIN_HEIGHT_PX + extra * metrics::home::COMPOSER_LINE_HEIGHT_PX;
    height.min(metrics::home::COMPOSER_MAX_HEIGHT_PX) as i32
}

/// Provider bar display state derived strictly from BEAM fields.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ProviderDisplay {
    /// `provider_status == 0`: clickable `"Connect provider ›"` emitting `pick_model`.
    ConnectProvider(String),
    /// `provider_status == 1`: clickable `"● Model · Thinking ▾"` emitting `pick_model`.
    Connected(String),
    /// `provider_status == 2`: clickable loading or extension install status with orbit ring emitting `pick_model`.
    Installing(String),
}

/// Computes the composer provider control display state.
pub fn provider_display(home: &EmptyStateHome) -> ProviderDisplay {
    match home.provider_status {
        PROVIDER_NONE => ProviderDisplay::ConnectProvider("Connect provider ›".to_string()),
        PROVIDER_INSTALLING => {
            let label = decode_utf8(&home.installing_label);
            let label = if label.is_empty() {
                "Installing…".to_string()
            } else {
                label
            };
            ProviderDisplay::Installing(label)
        }
        _ => {
            let model = decode_utf8(&home.model_label);
            let thinking = decode_utf8(&home.thinking_label);
            let text = match (model.is_empty(), thinking.is_empty()) {
                (true, true) => "Select model ▾".to_string(),
                (false, true) => format!("{model} ▾"),
                (true, false) => format!("{thinking} ▾"),
                (false, false) => format!("{model} · {thinking} ▾"),
            };
            ProviderDisplay::Connected(text)
        }
    }
}

/// A passive badge rendered on a project row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProjectBadgeKind {
    NeedsYou,
    Working,
}

/// Returns the non-zero status badges for a `Recent projects` row (both shown when both are non-zero).
pub fn project_badges(item: &EmptyStateItem) -> Vec<(ProjectBadgeKind, String)> {
    let mut badges = Vec::new();
    if item.needs_you_count > 0 {
        badges.push((
            ProjectBadgeKind::NeedsYou,
            format!("{} needs you", item.needs_you_count),
        ));
    }
    if item.working_count > 0 {
        badges.push((
            ProjectBadgeKind::Working,
            format!("{} working", item.working_count),
        ));
    }
    badges
}

/// Returns the status badge text and semantic tone for a `Recent chats` row.
/// Per `#6108`, `"2 to review"` rides on `state_code == 3` (`done`) with text in `meta` (or `detail`).
pub fn chat_status_badge(item: &EmptyStateItem) -> Option<(u8, String)> {
    match item.state_code {
        STATE_NEEDS_YOU => Some((STATE_NEEDS_YOU, "Needs you".to_string())),
        STATE_WORKING => Some((STATE_WORKING, "Working".to_string())),
        STATE_DONE => {
            let meta = decode_utf8(&item.meta);
            let text = if !meta.is_empty() {
                meta
            } else {
                "Done".to_string()
            };
            Some((STATE_DONE, text))
        }
        _ => None,
    }
}

/// Partitioned contents of section `7` (`Recent chats`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RecentChatsSplit<'a> {
    pub active: Vec<&'a EmptyStateItem>,
    pub earlier: Vec<&'a EmptyStateItem>,
    pub footer_action: Option<&'a EmptyStateItem>,
}

/// Splits section `7` (`Recent chats`) into `ACTIVE`, `EARLIER`, and the footer `All sessions` action.
pub fn split_recent_chats<'a>(section: &'a EmptyStateSection) -> RecentChatsSplit<'a> {
    let mut active = Vec::new();
    let mut earlier = Vec::new();
    let mut footer_action = None;
    for item in &section.items {
        if item.kind == ItemKind::Action {
            if item.id.as_slice() == ALL_SESSIONS_ITEM_ID.as_bytes() || footer_action.is_none() {
                footer_action = Some(item);
            }
        } else if item.group == GROUP_ACTIVE {
            active.push(item);
        } else {
            earlier.push(item);
        }
    }
    RecentChatsSplit {
        active,
        earlier,
        footer_action,
    }
}

/// Returns the active-count pill text when non-zero; hidden (`None`) when `0`.
pub fn active_count_pill_text(active_count: u16) -> Option<String> {
    (active_count > 0).then(|| format!("{active_count} active"))
}

/// Finds a section in `home` by id.
pub fn find_section(home: &EmptyStateHome, id: SectionId) -> Option<&EmptyStateSection> {
    home.sections.iter().find(|s| s.section_id == id)
}

/// Returns whether a quick-action button should use the promoted primary style.
pub fn is_primary_action(home: &EmptyStateHome, item: &EmptyStateItem) -> bool {
    let id = item.id.as_slice();
    (home.place == PLACE_OUTSIDE && id == NEW_PROJECT_ITEM_ID.as_bytes())
        || (home.place == PLACE_FOLDER && id == ADD_PROJECT_ITEM_ID.as_bytes())
}

/// Computes the next vertical scroll adjustment value to keep `[target_top, target_bottom]` inside the visible viewport `[current, current + page]`.
pub fn next_scroll_offset(
    current: f64,
    page: f64,
    upper: f64,
    target_top: f64,
    target_bottom: f64,
) -> Option<f64> {
    if page <= 0.0 || target_bottom > upper + 0.5 {
        return None;
    }
    if upper <= page {
        return None;
    }
    if target_top < current {
        Some(target_top.max(0.0))
    } else if target_bottom > current + page {
        let max_scroll = (upper - page).max(0.0);
        Some((target_bottom - page).clamp(0.0, max_scroll))
    } else {
        None
    }
}

/// Returns whether the pinned `All sessions` footer action owns list focus.
pub fn is_footer_focused(home: &EmptyStateHome, footer_id: &[u8]) -> bool {
    home.composer_focused == 0
        && !home.focused_id.is_empty()
        && home.focused_id.as_slice() == footer_id
}

/// Activates a positional recent file or project via its existing wire route.
fn activate_position_action(item_id: Vec<u8>) -> GuiAction {
    GuiAction::EmptyStateActivate { item_id }
}

/// Activates a Next action, the All sessions footer, or an exact conversation row.
fn activate_item_action(item_id: impl Into<Vec<u8>>) -> GuiAction {
    GuiAction::SurfaceActionPayload {
        surface_id: SURFACE_EMPTY_STATE,
        offer: SINGLETON_OFFER,
        action_id: b"activate_item".to_vec(),
        row_id: 0,
        aux_id: 0,
        payload: item_id.into(),
    }
}

/// Returns the outbound `GuiAction` for opening the Home Act Menu on a project, file, or chat row (`surface_id: 192`, `offer: 1`, `action_id: "act_menu"`, `payload: item_id`).
pub fn act_menu_action(item_id: impl Into<Vec<u8>>) -> GuiAction {
    GuiAction::SurfaceActionPayload {
        surface_id: SURFACE_EMPTY_STATE,
        offer: SINGLETON_OFFER,
        action_id: b"act_menu".to_vec(),
        row_id: 0,
        aux_id: 0,
        payload: item_id.into(),
    }
}

fn home_surface_action(action_id: &[u8], row_id: u64) -> GuiAction {
    GuiAction::SurfaceAction {
        surface_id: SURFACE_EMPTY_STATE,
        offer: SINGLETON_OFFER,
        action_id: action_id.to_vec(),
        row_id,
    }
}

/// Returns the outbound `GuiAction` for clicking the model selector or `Connect provider ›`.
pub fn pick_model_action() -> GuiAction {
    home_surface_action(b"pick_model", 0)
}

/// Returns the outbound `GuiAction` for clicking `Review N files`.
pub fn review_action() -> GuiAction {
    home_surface_action(b"review", 0)
}

/// Returns the outbound `GuiAction` for removing an attached image chip from the Home composer.
pub fn remove_composer_image_action(id: u64) -> GuiAction {
    home_surface_action(b"composer_remove_image", id)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ScrollReveal {
    Pending,
    Done { moved: bool },
}

fn scroll_widget_into_view(scroller: &gtk::ScrolledWindow, target: &gtk::Widget) -> ScrollReveal {
    let Some(viewport) = scroller.child() else {
        return ScrollReveal::Pending;
    };
    let adj = scroller.vadjustment();
    let page = adj.page_size();
    let upper = adj.upper();
    if page <= 0.0 || target.height() <= 0 {
        return ScrollReveal::Pending;
    }
    let Some(bounds) = target.compute_bounds(&viewport) else {
        return ScrollReveal::Pending;
    };
    if bounds.height() <= 0.0 {
        return ScrollReveal::Pending;
    }
    let current = adj.value();
    let top = current + f64::from(bounds.y());
    let bottom = top + f64::from(bounds.height());
    if bottom > upper + 0.5 {
        return ScrollReveal::Pending;
    }
    if let Some(next) = next_scroll_offset(current, page, upper, top, bottom) {
        let moved = (next - current).abs() > 0.5;
        if moved {
            adj.set_value(next);
        }
        ScrollReveal::Done { moved }
    } else {
        ScrollReveal::Done { moved: false }
    }
}

fn extract_and_send_home_raw_image(
    drop: gdk::Drop,
    release_offer: u64,
    drop_id: u32,
    suggested_name: String,
    inner: Rc<HomeInner>,
) {
    let formats = drop.formats();
    if let Some(mime) = preferred_raw_image_mime(&formats) {
        let drop_clone = drop.clone();
        drop.read_async(
            &[mime],
            glib::Priority::DEFAULT,
            None::<&gio::Cancellable>,
            move |res| {
                if !inner.root.is_visible() || inner.composer_image_offer.get() != release_offer {
                    inner.cancel_image_promise(release_offer, drop_id);
                    inner.record_local_refusal("The Home draft changed. Drop the image again.");
                    drop_clone.finish(gdk::DragAction::empty());
                    return;
                }
                match res {
                    Ok((stream, resolved_mime)) => {
                        let media_type = resolved_mime.to_string();
                        read_stream_capped(stream, move |bytes_res| {
                            if !inner.root.is_visible()
                                || inner.composer_image_offer.get() != release_offer
                            {
                                inner.cancel_image_promise(release_offer, drop_id);
                                inner.record_local_refusal(
                                    "The Home draft changed. Drop the image again.",
                                );
                                drop_clone.finish(gdk::DragAction::empty());
                                return;
                            }
                            match bytes_res {
                                Ok(bytes) => {
                                    let sent = inner.commit_drop_raw_image_with_drop_id(
                                        release_offer,
                                        Some(drop_id),
                                        &media_type,
                                        &suggested_name,
                                        "",
                                        &bytes,
                                    );
                                    if !sent {
                                        inner.cancel_image_promise(release_offer, drop_id);
                                    }
                                    drop_clone.finish(if sent {
                                        gdk::DragAction::COPY
                                    } else {
                                        gdk::DragAction::empty()
                                    });
                                }
                                Err(_) => {
                                    inner.cancel_image_promise(release_offer, drop_id);
                                    inner.record_local_refusal(
                                        "Not attached: could not read dropped image data",
                                    );
                                    drop_clone.finish(gdk::DragAction::empty());
                                }
                            }
                        });
                    }
                    Err(_) => {
                        inner.cancel_image_promise(release_offer, drop_id);
                        inner.record_local_refusal(
                            "Not attached: could not read dropped image data",
                        );
                        drop_clone.finish(gdk::DragAction::empty());
                    }
                }
            },
        );
        return;
    }

    if formats.contains_type(gdk::Texture::static_type()) {
        let drop_clone = drop.clone();
        drop.read_value_async(
            gdk::Texture::static_type(),
            glib::Priority::DEFAULT,
            None::<&gio::Cancellable>,
            move |res| {
                if !inner.root.is_visible() || inner.composer_image_offer.get() != release_offer {
                    inner.cancel_image_promise(release_offer, drop_id);
                    inner.record_local_refusal("The Home draft changed. Drop the image again.");
                    drop_clone.finish(gdk::DragAction::empty());
                    return;
                }
                let Ok(val) = res else {
                    inner.cancel_image_promise(release_offer, drop_id);
                    inner.record_local_refusal("Not attached: could not read dropped image data");
                    drop_clone.finish(gdk::DragAction::empty());
                    return;
                };
                let Ok(texture) = val.get::<gdk::Texture>() else {
                    inner.cancel_image_promise(release_offer, drop_id);
                    inner.record_local_refusal("Not attached: could not read dropped image data");
                    drop_clone.finish(gdk::DragAction::empty());
                    return;
                };
                let bytes = texture.save_to_png_bytes().as_ref().to_vec();
                let sent = inner.commit_drop_raw_image_with_drop_id(
                    release_offer,
                    Some(drop_id),
                    "image/png",
                    &suggested_name,
                    "",
                    &bytes,
                );
                if !sent {
                    inner.cancel_image_promise(release_offer, drop_id);
                }
                drop_clone.finish(if sent {
                    gdk::DragAction::COPY
                } else {
                    gdk::DragAction::empty()
                });
            },
        );
        return;
    }

    inner.cancel_image_promise(release_offer, drop_id);
    inner.record_local_refusal("Can't attach dropped item · PNG, JPEG, GIF or WebP only");
    drop.finish(gdk::DragAction::empty());
}

fn decode_utf8(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

fn clear_flowbox(container: &gtk::FlowBox) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

/// Home Hub (`SurfaceKind::EmptyState`).
pub struct HomeSurface {
    inner: Rc<HomeInner>,
}

struct HomeInner {
    sink: IntentSink,
    root: gtk::Overlay,
    scroller: gtk::ScrolledWindow,
    content_box: gtk::Box,
    header_box: gtk::Box,
    two_col_grid: gtk::Grid,
    stacked_box: gtk::Box,
    left_col: gtk::Box,
    right_col: gtk::Box,
    composer_card: gtk::Box,
    composer_drop_overlay: gtk::Overlay,
    drop_overlay: Rc<ConversationDropOverlay>,
    composer_view: gtk::TextView,
    composer_scroll: gtk::ScrolledWindow,
    composer_placeholder: gtk::Label,
    composer_hint_box: gtk::Box,
    attachments_flow: gtk::FlowBox,
    composer_controls_box: gtk::Box,
    drop_refusal_label: gtk::Label,
    drop_refusal_timer: Rc<RefCell<Option<glib::SourceId>>>,
    send_button: RefCell<Option<gtk::Button>>,
    composer_legend_box: gtk::Box,
    actions_flow: gtk::FlowBox,
    primary_card: gtk::Box,
    primary_header: gtk::Box,
    primary_body: gtk::Box,
    chats_card: gtk::Box,
    chats_header: gtk::Box,
    chats_scroll: gtk::ScrolledWindow,
    chats_body: gtk::Box,
    chats_footer: gtk::Box,
    pane_width: Cell<i32>,
    layout_mode: Cell<HomeLayoutMode>,
    composer_focused: Cell<bool>,
    composer_image_offer: Cell<u64>,
    has_composer_images: Cell<bool>,
    composing: Cell<bool>,
    composer_over_limit: Cell<bool>,
    user_action_depth: Cell<u32>,
    pending_user_action_change: Cell<bool>,
    applying_text: Cell<bool>,
    composer_reconciler: RefCell<PickerQueryReconciler>,
    composer_last_adopted: RefCell<String>,
    applying_focus: Cell<bool>,
    pending_outer_scroll: Cell<bool>,
    pending_chat_scroll: Cell<bool>,
    reveal_tick_active: Cell<bool>,
    last_focus_key: RefCell<Option<(u8, Vec<u8>)>>,
    focused_outer_target: RefCell<Option<gtk::Widget>>,
    focused_chat_target: RefCell<Option<gtk::Widget>>,
    last_home: RefCell<Option<EmptyStateHome>>,
}

impl HomeSurface {
    pub fn new(sink: IntentSink) -> HomeSurface {
        let root = gtk::Overlay::builder()
            .hexpand(true)
            .vexpand(true)
            .css_classes(["minga-home-surface"])
            .visible(false)
            .build();

        let scroller = gtk::ScrolledWindow::builder()
            .hexpand(true)
            .vexpand(true)
            .build();
        scroller.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);

        let content_outer = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .halign(gtk::Align::Fill)
            .css_classes(["minga-home-content"])
            .build();

        let content_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::home::HEADER_TO_GRID_GAP_PX as i32)
            .hexpand(true)
            .halign(gtk::Align::Center)
            .build();

        let header_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::LG as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();

        let left_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::home::LEFT_STACK_GAP_PX as i32)
            .hexpand(true)
            .build();
        let right_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .build();

        // Option A + Style 3 composer card
        let composer_section = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();
        let composer_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .css_classes(["minga-home-composer"])
            .build();

        let input_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .css_classes(["minga-home-composer-input-wrap"])
            .build();

        let input_overlay = gtk::Overlay::builder().hexpand(true).build();
        let composer_scroll = gtk::ScrolledWindow::builder().hexpand(true).build();
        composer_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
        composer_scroll.set_propagate_natural_height(true);
        composer_scroll.set_min_content_height(metrics::home::COMPOSER_MIN_HEIGHT_PX as i32);
        composer_scroll.set_max_content_height(metrics::home::COMPOSER_MAX_HEIGHT_PX as i32);

        let composer_view = gtk::TextView::builder()
            .hexpand(true)
            .css_classes(["minga-home-composer-view"])
            .build();
        composer_view.set_wrap_mode(gtk::WrapMode::WordChar);
        composer_view.set_accepts_tab(false);
        composer_view.set_top_margin(0);
        composer_view.set_bottom_margin(0);
        composer_view.set_left_margin(0);
        composer_view.set_right_margin(0);
        composer_view.update_property(&[gtk::accessible::Property::Label("Prompt")]);
        composer_scroll.set_child(Some(&composer_view));

        let composer_placeholder = gtk::Label::builder()
            .xalign(0.0)
            .yalign(0.0)
            .wrap(true)
            .can_target(false)
            .focusable(false)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::Start)
            .css_classes(["minga-home-composer-placeholder"])
            .build();
        input_overlay.set_child(Some(&composer_scroll));
        input_overlay.add_overlay(&composer_placeholder);

        let composer_hint_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Start)
            .build();

        input_row.append(&input_overlay);
        input_row.append(&composer_hint_box);

        let composer_controls_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-home-composer-controls"])
            .build();

        let attachments_flow = gtk::FlowBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .homogeneous(false)
            .column_spacing(metrics::spacing::SM)
            .row_spacing(metrics::spacing::SM)
            .halign(gtk::Align::Start)
            .max_children_per_line(8)
            .visible(false)
            .css_classes(["minga-home-attachments"])
            .build();

        composer_card.append(&input_row);
        composer_card.append(&attachments_flow);
        composer_card.append(&composer_controls_box);

        let drop_overlay = Rc::new(ConversationDropOverlay::new());
        drop_overlay
            .outline_widget()
            .add_css_class("minga-home-drop-outline");
        drop_overlay.caption_widget().set_halign(gtk::Align::End);
        drop_overlay.caption_widget().set_valign(gtk::Align::Start);
        drop_overlay
            .caption_widget()
            .set_margin_top(metrics::spacing::SM as i32);
        drop_overlay
            .caption_widget()
            .set_margin_end(metrics::spacing::MD as i32);
        drop_overlay.caption_widget().set_margin_bottom(0);
        let composer_drop_overlay = gtk::Overlay::builder()
            .hexpand(true)
            .css_classes(["minga-home-composer-drop-overlay"])
            .build();
        composer_drop_overlay.set_child(Some(&composer_card));
        composer_drop_overlay.add_overlay(drop_overlay.outline_widget());
        composer_drop_overlay.add_overlay(drop_overlay.caption_widget());

        let drop_refusal_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .visible(false)
            .css_classes(["minga-home-drop-refusal"])
            .build();

        let composer_legend_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XL as i32)
            .visible(false)
            .css_classes(["minga-home-legend"])
            .build();

        composer_section.append(&composer_drop_overlay);
        composer_section.append(&drop_refusal_label);
        composer_section.append(&composer_legend_box);

        // Quick action strip
        let actions_flow = gtk::FlowBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .homogeneous(false)
            .column_spacing(metrics::spacing::MD)
            .row_spacing(metrics::home::ACTION_WRAP_V_GAP_PX)
            .halign(gtk::Align::Start)
            .max_children_per_line(8)
            .css_classes(["minga-home-actions"])
            .build();

        // Primary card (Recent projects / Recent files)
        let primary_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .css_classes(["minga-home-card"])
            .build();
        let primary_header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-home-card-header"])
            .build();
        let primary_body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .css_classes(["minga-home-card-body"])
            .build();
        primary_card.append(&primary_header);
        primary_card.append(&primary_body);

        left_col.append(&composer_section);
        left_col.append(&actions_flow);
        left_col.append(&primary_card);

        // Floating right Recent chats card (420px min-height on both Outside and Project Home)
        let chats_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .vexpand(true)
            .height_request(metrics::home::CHATS_MIN_HEIGHT_PX as i32)
            .css_classes(["minga-home-card", "minga-home-chats-card"])
            .build();
        let chats_header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .css_classes(["minga-home-card-header"])
            .build();
        let chats_scroll = gtk::ScrolledWindow::builder()
            .hexpand(true)
            .vexpand(true)
            .build();
        chats_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
        let chats_body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .vexpand(true)
            .css_classes(["minga-home-card-body"])
            .build();
        chats_scroll.set_child(Some(&chats_body));
        let chats_footer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .valign(gtk::Align::Center)
            .css_classes(["minga-home-card-footer"])
            .build();
        chats_card.append(&chats_header);
        chats_card.append(&chats_scroll);
        chats_card.append(&chats_footer);

        right_col.append(&chats_card);

        // Two-column 7:5 grid (default >= 840 px) and stacked vertical box (< 840 px)
        let two_col_grid = gtk::Grid::builder()
            .column_homogeneous(true)
            .column_spacing(0)
            .hexpand(true)
            .build();
        let half_gap_l = (metrics::home::COLUMN_GAP_PX / 2 + 2) as i32;
        let half_gap_r = (metrics::home::COLUMN_GAP_PX as i32) - half_gap_l;
        left_col.set_margin_end(half_gap_l);
        right_col.set_margin_start(half_gap_r);
        two_col_grid.attach(&left_col, 0, 0, metrics::home::COLUMN_LEFT_FR, 1);
        two_col_grid.attach(
            &right_col,
            metrics::home::COLUMN_LEFT_FR,
            0,
            metrics::home::COLUMN_RIGHT_FR,
            1,
        );

        let stacked_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::home::LEFT_STACK_GAP_PX as i32)
            .hexpand(true)
            .visible(false)
            .build();

        let grid_host = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .build();
        grid_host.append(&two_col_grid);
        grid_host.append(&stacked_box);

        content_box.append(&header_box);
        content_box.append(&grid_host);
        content_outer.append(&content_box);
        scroller.set_child(Some(&content_outer));
        root.set_child(Some(&scroller));

        // Non-targeting overlay sizer to measure the exact Home-pane width (not window width).
        let sizer = gtk::DrawingArea::builder()
            .hexpand(true)
            .vexpand(true)
            .can_target(false)
            .focusable(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .build();
        root.add_overlay(&sizer);

        let inner = Rc::new(HomeInner {
            sink,
            root,
            scroller,
            content_box,
            header_box,
            two_col_grid,
            stacked_box,
            left_col,
            right_col,
            composer_card,
            composer_drop_overlay,
            drop_overlay,
            composer_view,
            composer_scroll,
            composer_placeholder,
            composer_hint_box,
            attachments_flow,
            composer_controls_box,
            drop_refusal_label,
            drop_refusal_timer: Rc::new(RefCell::new(None)),
            send_button: RefCell::new(None),
            composer_legend_box,
            actions_flow,
            primary_card,
            primary_header,
            primary_body,
            chats_card,
            chats_header,
            chats_scroll,
            chats_body,
            chats_footer,
            pane_width: Cell::new(0),
            layout_mode: Cell::new(HomeLayoutMode::TwoColumn),
            composer_focused: Cell::new(false),
            composer_image_offer: Cell::new(0),
            has_composer_images: Cell::new(false),
            composing: Cell::new(false),
            composer_over_limit: Cell::new(false),
            user_action_depth: Cell::new(0),
            pending_user_action_change: Cell::new(false),
            applying_text: Cell::new(false),
            composer_reconciler: RefCell::new(PickerQueryReconciler::new()),
            composer_last_adopted: RefCell::new(String::new()),
            applying_focus: Cell::new(false),
            pending_outer_scroll: Cell::new(false),
            pending_chat_scroll: Cell::new(false),
            reveal_tick_active: Cell::new(false),
            last_focus_key: RefCell::new(None),
            focused_outer_target: RefCell::new(None),
            focused_chat_target: RefCell::new(None),
            last_home: RefCell::new(None),
        });

        inner.connect_signals(&sizer);
        inner.install_drop_target();
        HomeSurface { inner }
    }

    /// Returns true while `*home*` is visible and its composer input owns keyboard focus.
    pub fn composer_owns_input(&self) -> bool {
        self.inner.root.is_visible()
            && self.inner.composer_focused.get()
            && self.inner.composer_view.has_focus()
    }

    /// Returns true while `*home*` is visible and the BEAM expects its composer to hold focus.
    pub fn composer_wants_focus(&self) -> bool {
        self.inner.root.is_visible() && self.inner.composer_focused.get()
    }

    /// Returns true while the `*home*` composer `gtk::TextView` has active input-method preedit.
    pub fn composer_composing(&self) -> bool {
        self.inner.composing.get()
    }

    /// Restores GTK focus to the `*home*` composer when `*home*` is open and BEAM focus is on the composer.
    pub fn grab_composer_focus(&self) -> bool {
        if self.composer_wants_focus() && !self.inner.composer_view.has_focus() {
            self.inner.applying_focus.set(true);
            let focused = self.inner.composer_view.grab_focus();
            self.inner.applying_focus.set(false);
            focused
        } else {
            false
        }
    }

    /// Composer `gtk::TextView` widget.
    pub fn composer_view(&self) -> &gtk::TextView {
        &self.inner.composer_view
    }

    /// Shared drop overlay mounted around the Home composer card.
    pub fn drop_overlay(&self) -> &ConversationDropOverlay {
        &self.inner.drop_overlay
    }

    /// Currently visible drop refusal feedback message, if any.
    pub fn drop_refusal_message(&self) -> Option<String> {
        self.inner
            .drop_refusal_label
            .is_visible()
            .then(|| self.inner.drop_refusal_label.label().to_string())
    }

    /// Drives the Home composer drag preview for local file paths.
    pub fn preview_drop_paths(&self, paths: &[&Path]) -> Option<ConversationDropPreview> {
        if !self.inner.root.is_visible() || self.inner.composer_image_offer.get() == 0 {
            return None;
        }
        let preview = ConversationDropPreview::from_paths(paths);
        self.inner.drop_overlay.show(preview.clone());
        Some(preview)
    }

    /// Drives the Home composer drag preview for raw image data.
    pub fn preview_drop_raw_image(
        &self,
        suggested_name: Option<&str>,
    ) -> Option<ConversationDropPreview> {
        if !self.inner.root.is_visible() || self.inner.composer_image_offer.get() == 0 {
            return None;
        }
        let preview = ConversationDropPreview::raw_image(suggested_name.map(str::to_string));
        self.inner.drop_overlay.show(preview.clone());
        Some(preview)
    }

    /// Clears active drag outline, caption, and refusal banner on the Home composer.
    pub fn clear_drop_feedback(&self) {
        self.inner.drop_overlay.clear();
        self.inner.clear_refusal_feedback();
    }

    /// Commits a local file drop onto the Home composer bound to `composer_image_offer`.
    pub fn commit_drop_paths(&self, paths: &[&Path]) -> bool {
        let offer = self.inner.composer_image_offer.get();
        self.inner.commit_drop_paths_with_offer(offer, paths)
    }

    /// Commits raw image data onto the Home composer bound to `composer_image_offer` (25 MB cap).
    pub fn commit_drop_raw_image(
        &self,
        media_type: &str,
        suggested_name: &str,
        source_label: &str,
        data: &[u8],
    ) -> bool {
        let offer = self.inner.composer_image_offer.get();
        self.inner.commit_drop_raw_image_with_offer(
            offer,
            media_type,
            suggested_name,
            source_label,
            data,
        )
    }

    /// Handles `Effect::DropResult` targeted at the Home composer: flashes refusal, displays feedback, and speaks via Orca.
    pub fn handle_drop_result(&self, result: &GuiDropResult) {
        self.inner
            .drop_overlay
            .handle_drop_result(&self.inner.root, result);
        if result.outcome == DropOutcome::Refused {
            let text = crate::editor::columns::checked_text(&result.announcement);
            let msg = if text.is_empty() {
                "Not attached: drop was refused."
            } else {
                text.as_ref()
            };
            self.inner.show_refusal_feedback(msg);
        } else {
            self.inner.clear_refusal_feedback();
        }
    }

    /// Clears transient Home drop/refusal state on BEAM reconnect.
    pub fn reset_connection_state(&self) {
        self.inner.composer_image_offer.set(0);
        self.inner.drop_overlay.reset();
        self.inner.clear_refusal_feedback();
    }

    /// Forces a pane width measurement (useful in tests and Storyboard sizing).
    pub fn set_pane_width(&self, width: i32) {
        self.inner.apply_pane_width(width);
    }
}

impl HomeInner {
    fn connect_signals(self: &Rc<Self>, sizer: &gtk::DrawingArea) {
        let weak: Weak<HomeInner> = Rc::downgrade(self);
        sizer.connect_resize(move |_, width, _height| {
            if let Some(inner) = weak.upgrade() {
                inner.apply_pane_width(width);
            }
        });

        for prop in ["upper", "page-size"] {
            let weak = Rc::downgrade(self);
            self.chats_scroll
                .vadjustment()
                .connect_notify_local(Some(prop), move |_, _| {
                    if let Some(inner) = weak.upgrade()
                        && inner.root.is_visible()
                        && !inner.composer_focused.get()
                        && inner.focused_chat_target.borrow().is_some()
                    {
                        inner.pending_chat_scroll.set(true);
                        if inner.focused_outer_target.borrow().is_some() {
                            inner.pending_outer_scroll.set(true);
                        }
                        inner.ensure_reveal_scheduled();
                    }
                });
        }

        for prop in ["upper", "page-size"] {
            let weak = Rc::downgrade(self);
            self.scroller
                .vadjustment()
                .connect_notify_local(Some(prop), move |_, _| {
                    if let Some(inner) = weak.upgrade()
                        && inner.root.is_visible()
                        && !inner.composer_focused.get()
                        && inner.focused_outer_target.borrow().is_some()
                    {
                        inner.pending_outer_scroll.set(true);
                        inner.ensure_reveal_scheduled();
                    }
                });
        }

        // Composer text changes -> surface_action_payload "composer_change" (coalesced per GTK user action so a replacement paste does not emit its intermediate deletion before the oversized insert)
        let buf = self.composer_view.buffer();
        let weak = Rc::downgrade(self);
        buf.connect_begin_user_action(move |_| {
            if let Some(inner) = weak.upgrade()
                && !inner.applying_text.get()
            {
                inner
                    .user_action_depth
                    .set(inner.user_action_depth.get().saturating_add(1));
            }
        });

        let weak = Rc::downgrade(self);
        buf.connect_changed(move |buffer| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            let text = buffer
                .text(&buffer.start_iter(), &buffer.end_iter(), false)
                .to_string();
            inner.composer_placeholder.set_visible(text.is_empty());
            let line_count = buffer.line_count().max(1) as usize;
            inner
                .composer_scroll
                .set_min_content_height(composer_height_for_lines(line_count));
            if let Some(btn) = inner.send_button.borrow().as_ref() {
                btn.set_sensitive(inner.has_composer_images.get() || !text.trim().is_empty());
            }
            if !inner.applying_text.get() {
                if inner.user_action_depth.get() > 0 {
                    inner.pending_user_action_change.set(true);
                } else {
                    inner.publish_composer_change(&text);
                }
            }
        });

        let weak = Rc::downgrade(self);
        buf.connect_end_user_action(move |buffer| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            let depth = inner.user_action_depth.get();
            if depth == 0 {
                return;
            }
            let next_depth = depth - 1;
            inner.user_action_depth.set(next_depth);
            if next_depth == 0
                && inner.pending_user_action_change.replace(false)
                && !inner.applying_text.get()
            {
                let text = buffer
                    .text(&buffer.start_iter(), &buffer.end_iter(), false)
                    .to_string();
                inner.publish_composer_change(&text);
            }
        });

        // Preedit tracking on composer_view so Return/Escape/Tab commit or cancel IM composition first
        let weak = Rc::downgrade(self);
        self.composer_view
            .connect_preedit_changed(move |_, preedit| {
                if let Some(inner) = weak.upgrade() {
                    inner.composing.set(!preedit.is_empty());
                }
            });

        // Composer focus enter -> surface_action "composer_focus" (1); leave -> clear stale preedit flag
        let focus_ctrl = gtk::EventControllerFocus::new();
        let weak = Rc::downgrade(self);
        focus_ctrl.connect_enter(move |_| {
            let Some(inner) = weak.upgrade() else {
                return;
            };
            if !inner.applying_focus.get() && !inner.composer_focused.get() {
                inner.sink.action(home_surface_action(b"composer_focus", 1));
            }
        });
        let weak = Rc::downgrade(self);
        focus_ctrl.connect_leave(move |_| {
            if let Some(inner) = weak.upgrade() {
                inner.composing.set(false);
            }
        });
        self.composer_view.add_controller(focus_ctrl);

        // Composer Capture-phase key handling (Return, Alt+Return, Shift+Return, Escape, Tab)
        let key_ctrl = gtk::EventControllerKey::new();
        key_ctrl.set_propagation_phase(gtk::PropagationPhase::Capture);
        let weak = Rc::downgrade(self);
        key_ctrl.connect_key_pressed(move |_, keyval, _, state| {
            let Some(inner) = weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            if inner.composing.get() {
                return glib::Propagation::Proceed;
            }
            let is_return = matches!(keyval, gdk::Key::Return | gdk::Key::KP_Enter);
            let is_tab = matches!(keyval, gdk::Key::Tab | gdk::Key::ISO_Left_Tab);
            if keyval == gdk::Key::Escape || is_tab {
                inner.sink.action(home_surface_action(b"composer_focus", 0));
                return glib::Propagation::Stop;
            }
            if is_return {
                if state.intersects(gdk::ModifierType::ALT_MASK | gdk::ModifierType::SHIFT_MASK) {
                    let buf = inner.composer_view.buffer();
                    let _ = buf.insert_interactive_at_cursor("\n", true);
                    return glib::Propagation::Stop;
                }
                if !state
                    .intersects(gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SUPER_MASK)
                {
                    inner
                        .sink
                        .action(home_surface_action(b"composer_submit", 0));
                    return glib::Propagation::Stop;
                }
            }
            glib::Propagation::Proceed
        });
        self.composer_view.add_controller(key_ctrl);
    }

    fn install_drop_target(self: &Rc<Self>) {
        #[derive(Default)]
        struct ActiveHomeDrag {
            drop: Option<glib::WeakRef<gdk::Drop>>,
            preview: Option<ConversationDropPreview>,
        }

        let target =
            gtk::DropTargetAsync::new(Some(conversation_drop_formats()), gdk::DragAction::COPY);
        target.set_propagation_phase(gtk::PropagationPhase::Capture);
        let active_drag = Rc::new(RefCell::new(ActiveHomeDrag::default()));

        let weak = Rc::downgrade(self);
        target.connect_accept(move |_, gdk_drop| {
            let Some(inner) = weak.upgrade() else {
                return false;
            };
            if !inner.root.is_visible() || inner.composer_image_offer.get() == 0 {
                return false;
            }
            let formats = gdk_drop.formats();
            formats.contains_type(gdk::FileList::static_type())
                || formats.contain_mime_type("text/uri-list")
                || preferred_raw_image_mime(&formats).is_some()
                || formats.contains_type(gdk::Texture::static_type())
        });

        let update_motion = {
            let weak = Rc::downgrade(self);
            let active_drag = Rc::clone(&active_drag);
            Rc::new(move |gdk_drop: &gdk::Drop| -> gdk::DragAction {
                let Some(inner) = weak.upgrade() else {
                    return gdk::DragAction::empty();
                };
                if !inner.root.is_visible() || inner.composer_image_offer.get() == 0 {
                    inner.drop_overlay.clear();
                    return gdk::DragAction::empty();
                }

                let is_same = active_drag
                    .borrow()
                    .drop
                    .as_ref()
                    .and_then(|w| w.upgrade())
                    .is_some_and(|cur| cur == *gdk_drop);

                if !is_same {
                    let formats = gdk_drop.formats();
                    let mut drag = active_drag.borrow_mut();
                    drag.drop = Some(gdk_drop.downgrade());
                    if formats.contains_type(gdk::FileList::static_type())
                        || formats.contain_mime_type("text/uri-list")
                    {
                        let provisional = ConversationDropPreview::raw_image(None);
                        drag.preview = Some(provisional.clone());
                        drop(drag);
                        inner.drop_overlay.show(provisional);

                        let drop_weak = gdk_drop.downgrade();
                        let active_for_cb = Rc::clone(&active_drag);
                        let inner_for_cb = Rc::downgrade(&inner);
                        let has_raw = preferred_raw_image_mime(&formats).is_some()
                            || formats.contains_type(gdk::Texture::static_type());
                        gdk_drop.read_value_async(
                            gdk::FileList::static_type(),
                            glib::Priority::DEFAULT,
                            None::<&gio::Cancellable>,
                            move |res| {
                                let still_active = active_for_cb
                                    .borrow()
                                    .drop
                                    .as_ref()
                                    .and_then(|w| w.upgrade())
                                    .zip(drop_weak.upgrade())
                                    .is_some_and(|(a, b)| a == b);
                                if !still_active {
                                    return;
                                }
                                let Ok(val) = res else {
                                    return;
                                };
                                let Ok(list) = val.get::<gdk::FileList>() else {
                                    return;
                                };
                                let files = list.files();
                                let local_paths: Vec<PathBuf> =
                                    files.iter().filter_map(|f| f.path()).collect();
                                let refined = if !local_paths.is_empty() {
                                    ConversationDropPreview::from_paths(&local_paths)
                                } else {
                                    let name = files
                                        .first()
                                        .and_then(|f| suggested_name_from_uri(&f.uri()));
                                    if has_raw {
                                        ConversationDropPreview::raw_image(name)
                                    } else {
                                        ConversationDropPreview::from_candidates(&[
                                            DroppedCandidate {
                                                name,
                                                is_image: false,
                                            },
                                        ])
                                    }
                                };
                                active_for_cb.borrow_mut().preview = Some(refined.clone());
                                if let Some(inner) = inner_for_cb.upgrade() {
                                    inner.drop_overlay.show(refined);
                                }
                            },
                        );
                    } else if preferred_raw_image_mime(&formats).is_some()
                        || formats.contains_type(gdk::Texture::static_type())
                    {
                        let preview = ConversationDropPreview::raw_image(None);
                        drag.preview = Some(preview.clone());
                        drop(drag);
                        inner.drop_overlay.show(preview);
                    } else {
                        let preview =
                            ConversationDropPreview::from_candidates(&[DroppedCandidate {
                                name: None,
                                is_image: false,
                            }]);
                        drag.preview = Some(preview.clone());
                        drop(drag);
                        inner.drop_overlay.show(preview);
                    }
                }

                // Always advertise COPY while the Home drop target is offered so X11/GTK4
                // delivers `connect_drop` on pointer release even when the drag preview
                // flags unsupported files, letting validation show the refusal banner and
                // log to `*Messages*`.
                let _ = &active_drag;
                gdk::DragAction::COPY
            })
        };

        {
            let on_enter = Rc::clone(&update_motion);
            target.connect_drag_enter(move |_, drop, _, _| on_enter(drop));
        }
        {
            let on_motion = Rc::clone(&update_motion);
            target.connect_drag_motion(move |_, drop, _, _| on_motion(drop));
        }
        {
            let weak = Rc::downgrade(self);
            let active_drag = Rc::clone(&active_drag);
            target.connect_drag_leave(move |_, _| {
                *active_drag.borrow_mut() = ActiveHomeDrag::default();
                if let Some(inner) = weak.upgrade() {
                    inner.drop_overlay.clear();
                }
            });
        }
        {
            let weak = Rc::downgrade(self);
            let active_drag = Rc::clone(&active_drag);
            target.connect_drop(move |_, drop, _, _| {
                let Some(inner) = weak.upgrade() else {
                    drop.finish(gdk::DragAction::empty());
                    return false;
                };
                let release_offer = inner.composer_image_offer.get();
                *active_drag.borrow_mut() = ActiveHomeDrag::default();
                inner.drop_overlay.clear();
                if !inner.root.is_visible() || release_offer == 0 {
                    inner.record_local_refusal(
                        "Not attached: Home composer is not accepting image drops.",
                    );
                    drop.finish(gdk::DragAction::empty());
                    return false;
                }

                let drop_id = inner
                    .drop_overlay
                    .next_drop_id_with_mask(HOME_DROP_ID_MASK, true);
                if !inner.send_image_promise(release_offer, drop_id) {
                    inner.record_local_refusal(
                        "Not attached: Home composer could not accept the dropped item.",
                    );
                    drop.finish(gdk::DragAction::empty());
                    return false;
                }

                let formats = drop.formats();
                if formats.contains_type(gdk::FileList::static_type())
                    || formats.contain_mime_type("text/uri-list")
                {
                    let drop_clone = drop.clone();
                    let inner_cb = Rc::clone(&inner);
                    drop.read_value_async(
                        gdk::FileList::static_type(),
                        glib::Priority::DEFAULT,
                        None::<&gio::Cancellable>,
                        move |res| {
                            if !inner_cb.root.is_visible()
                                || inner_cb.composer_image_offer.get() != release_offer
                            {
                                inner_cb.cancel_image_promise(release_offer, drop_id);
                                inner_cb.record_local_refusal(
                                    "The Home draft changed. Drop the files again.",
                                );
                                drop_clone.finish(gdk::DragAction::empty());
                                return;
                            }
                            let files = res
                                .ok()
                                .and_then(|v| v.get::<gdk::FileList>().ok())
                                .map(|l| l.files())
                                .unwrap_or_default();
                            let local_paths: Vec<PathBuf> =
                                files.iter().filter_map(|f| f.path()).collect();
                            if !local_paths.is_empty() {
                                let refs: Vec<&Path> =
                                    local_paths.iter().map(PathBuf::as_path).collect();
                                let sent = inner_cb.commit_drop_paths_with_drop_id(
                                    release_offer,
                                    Some(drop_id),
                                    &refs,
                                );
                                if !sent {
                                    inner_cb.cancel_image_promise(release_offer, drop_id);
                                }
                                drop_clone.finish(if sent {
                                    gdk::DragAction::COPY
                                } else {
                                    gdk::DragAction::empty()
                                });
                            } else {
                                let suggested = files
                                    .first()
                                    .and_then(|f| suggested_name_from_uri(&f.uri()))
                                    .unwrap_or_default();
                                extract_and_send_home_raw_image(
                                    drop_clone,
                                    release_offer,
                                    drop_id,
                                    suggested,
                                    inner_cb,
                                );
                            }
                        },
                    );
                    return true;
                }

                extract_and_send_home_raw_image(
                    drop.clone(),
                    release_offer,
                    drop_id,
                    String::new(),
                    inner,
                );
                true
            });
        }

        self.composer_drop_overlay.add_controller(target);
    }

    fn show_refusal_feedback(&self, message: &str) {
        if let Some(timer) = self.drop_refusal_timer.borrow_mut().take() {
            timer.remove();
        }
        self.drop_refusal_label.set_label(message);
        self.drop_refusal_label.set_visible(true);
        self.root
            .announce(message, gtk::AccessibleAnnouncementPriority::High);

        let label_weak = self.drop_refusal_label.downgrade();
        let timer_ref = Rc::clone(&self.drop_refusal_timer);
        let timer =
            glib::timeout_add_local_once(Duration::from_millis(DROP_REFUSAL_HIDE_MS), move || {
                *timer_ref.borrow_mut() = None;
                if let Some(label) = label_weak.upgrade() {
                    label.set_visible(false);
                    label.set_label("");
                }
            });
        *self.drop_refusal_timer.borrow_mut() = Some(timer);
    }

    fn clear_refusal_feedback(&self) {
        if let Some(timer) = self.drop_refusal_timer.borrow_mut().take() {
            timer.remove();
        }
        self.drop_refusal_label.set_visible(false);
        self.drop_refusal_label.set_label("");
    }

    fn send_image_promise(&self, offer: u64, drop_id: u32) -> bool {
        self.sink.action(GuiAction::SurfaceActionPayload {
            surface_id: SURFACE_EMPTY_STATE,
            offer: SINGLETON_OFFER,
            action_id: b"composer_image_promise".to_vec(),
            row_id: u64::from(drop_id),
            aux_id: offer,
            payload: Vec::new(),
        })
    }

    fn cancel_image_promise(&self, offer: u64, drop_id: u32) {
        self.sink.action(GuiAction::SurfaceActionPayload {
            surface_id: SURFACE_EMPTY_STATE,
            offer: SINGLETON_OFFER,
            action_id: b"composer_image_cancel".to_vec(),
            row_id: u64::from(drop_id),
            aux_id: offer,
            payload: Vec::new(),
        });
    }

    fn record_local_refusal(&self, message: &str) {
        self.drop_overlay.flash_refusal();
        self.show_refusal_feedback(message);
        self.sink.log_warning(message);
    }

    fn commit_drop_paths_with_offer(&self, offer: u64, paths: &[&Path]) -> bool {
        self.commit_drop_paths_with_drop_id(offer, None, paths)
    }

    fn commit_drop_paths_with_drop_id(
        &self,
        offer: u64,
        reserved_drop_id: Option<u32>,
        paths: &[&Path],
    ) -> bool {
        self.drop_overlay.clear();
        if !self.root.is_visible() || offer == 0 || self.composer_image_offer.get() != offer {
            self.record_local_refusal("The Home draft changed. Drop the files again.");
            return false;
        }
        let preview = ConversationDropPreview::from_paths(paths);
        if preview.verdict == DropVerdict::Refused {
            let msg = format!("{} {}", preview.caption, preview.reason);
            self.record_local_refusal(msg.trim());
            return false;
        }
        let image_paths: Vec<Vec<u8>> = paths
            .iter()
            .filter(|p| {
                p.extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(is_image_extension)
            })
            .map(|p| p.as_os_str().as_encoded_bytes().to_vec())
            .collect();
        if image_paths.is_empty() {
            self.record_local_refusal("Can't attach file · PNG, JPEG, GIF or WebP only");
            return false;
        }
        let drop_id = reserved_drop_id.unwrap_or_else(|| {
            self.drop_overlay
                .next_drop_id_with_mask(HOME_DROP_ID_MASK, true)
        });
        self.clear_refusal_feedback();
        self.sink.action(GuiAction::DropFiles {
            drop_id,
            target: DropTarget::Home(offer),
            paths: image_paths,
        })
    }

    fn commit_drop_raw_image_with_offer(
        &self,
        offer: u64,
        media_type: &str,
        suggested_name: &str,
        source_label: &str,
        data: &[u8],
    ) -> bool {
        self.commit_drop_raw_image_with_drop_id(
            offer,
            None,
            media_type,
            suggested_name,
            source_label,
            data,
        )
    }

    fn commit_drop_raw_image_with_drop_id(
        &self,
        offer: u64,
        reserved_drop_id: Option<u32>,
        media_type: &str,
        suggested_name: &str,
        source_label: &str,
        data: &[u8],
    ) -> bool {
        self.drop_overlay.clear();
        if !self.root.is_visible() || offer == 0 || self.composer_image_offer.get() != offer {
            self.record_local_refusal("The Home draft changed. Drop the image again.");
            return false;
        }
        if let Err(msg) = validate_raw_image_bytes(data, suggested_name) {
            self.record_local_refusal(&msg);
            return false;
        }
        let drop_id = reserved_drop_id.unwrap_or_else(|| {
            self.drop_overlay
                .next_drop_id_with_mask(HOME_DROP_ID_MASK, true)
        });
        self.clear_refusal_feedback();
        self.sink.action(GuiAction::DropImageData {
            drop_id,
            target: DropTarget::Home(offer),
            media_type: media_type.as_bytes().to_vec(),
            suggested_name: suggested_name.as_bytes().to_vec(),
            source_label: source_label.as_bytes().to_vec(),
            data: data.to_vec(),
        })
    }

    fn replace_composer_text(&self, previous: &str, next: &str) {
        let buf = self.composer_view.buffer();
        let prev_pos = buf.cursor_position();
        let caret = adopted_caret_position(prev_pos, previous, next);
        self.applying_text.set(true);
        self.pending_user_action_change.set(false);
        buf.set_text(next);
        let iter = buf.iter_at_offset(caret);
        buf.place_cursor(&iter);
        self.pending_user_action_change.set(false);
        self.applying_text.set(false);
    }

    fn publish_composer_change(&self, text: &str) {
        let (payload, over_limit) = outbound_composer_change_bytes(text);
        self.composer_over_limit.set(over_limit);
        let mut next = self.composer_reconciler.borrow().clone();
        let aux_id = if over_limit {
            0
        } else {
            let Some(edit) = next.record_local_edit(text) else {
                return;
            };
            u64::from(edit.sequence)
        };
        if self.sink.action(GuiAction::SurfaceActionPayload {
            surface_id: SURFACE_EMPTY_STATE,
            offer: SINGLETON_OFFER,
            action_id: b"composer_change".to_vec(),
            row_id: 0,
            aux_id,
            payload,
        }) {
            if !over_limit {
                *self.composer_reconciler.borrow_mut() = next;
            }
        } else {
            self.composer_over_limit.set(false);
            let revert = self.composer_last_adopted.borrow().clone();
            self.replace_composer_text(text, &revert);
        }
    }

    fn apply_pane_width(&self, width: i32) {
        if width <= 0 || self.pane_width.get() == width {
            return;
        }
        self.pane_width.set(width);
        let avail = (width - 2 * metrics::home::OUTER_PAD_H_PX as i32).max(0);
        let content_w = avail.min(metrics::home::MAX_WIDTH_PX as i32);
        self.content_box.set_width_request(content_w);

        let next_mode = layout_mode_for_width(width);
        if self.layout_mode.get() == next_mode {
            return;
        }
        self.layout_mode.set(next_mode);
        self.reparent_columns(next_mode);
        if let Some(home) = self.last_home.borrow().as_ref() {
            self.render_header(home);
        }
    }

    fn reparent_columns(&self, mode: HomeLayoutMode) {
        if let Some(parent) = self.left_col.parent() {
            if parent == self.two_col_grid.clone().upcast::<gtk::Widget>() {
                self.two_col_grid.remove(&self.left_col);
            } else if parent == self.stacked_box.clone().upcast::<gtk::Widget>() {
                self.stacked_box.remove(&self.left_col);
            }
        }
        if let Some(parent) = self.right_col.parent() {
            if parent == self.two_col_grid.clone().upcast::<gtk::Widget>() {
                self.two_col_grid.remove(&self.right_col);
            } else if parent == self.stacked_box.clone().upcast::<gtk::Widget>() {
                self.stacked_box.remove(&self.right_col);
            }
        }
        match mode {
            HomeLayoutMode::TwoColumn => {
                self.chats_card.remove_css_class("minga-home-chats-stacked");
                self.chats_card
                    .set_height_request(metrics::home::CHATS_MIN_HEIGHT_PX as i32);
                self.primary_card.set_vexpand(true);
                self.primary_body.set_vexpand(true);
                self.chats_scroll.set_propagate_natural_height(false);
                self.chats_scroll.set_max_content_height(-1);
                let half_gap_l = (metrics::home::COLUMN_GAP_PX / 2 + 2) as i32;
                let half_gap_r = (metrics::home::COLUMN_GAP_PX as i32) - half_gap_l;
                self.left_col.set_margin_end(half_gap_l);
                self.right_col.set_margin_start(half_gap_r);
                self.two_col_grid
                    .attach(&self.left_col, 0, 0, metrics::home::COLUMN_LEFT_FR, 1);
                self.two_col_grid.attach(
                    &self.right_col,
                    metrics::home::COLUMN_LEFT_FR,
                    0,
                    metrics::home::COLUMN_RIGHT_FR,
                    1,
                );
                self.two_col_grid.set_visible(true);
                self.stacked_box.set_visible(false);
            }
            HomeLayoutMode::Stacked => {
                self.chats_card.add_css_class("minga-home-chats-stacked");
                self.chats_card.set_height_request(-1);
                self.primary_card.set_vexpand(false);
                self.primary_body.set_vexpand(false);
                let max_stacked_scroll = (metrics::home::CHATS_MIN_HEIGHT_PX
                    - metrics::home::CARD_HEADER_HEIGHT_PX
                    - metrics::home::CARD_FOOTER_HEIGHT_PX)
                    as i32;
                self.chats_scroll.set_propagate_natural_height(true);
                self.chats_scroll.set_max_content_height(max_stacked_scroll);
                self.left_col.set_margin_end(0);
                self.right_col.set_margin_start(0);
                self.stacked_box.append(&self.left_col);
                self.stacked_box.append(&self.right_col);
                self.two_col_grid.set_visible(false);
                self.stacked_box.set_visible(true);
            }
        }
    }

    fn render_home(
        self: &Rc<Self>,
        home: &EmptyStateHome,
        allow_composer_focus: bool,
        force_authoritative: bool,
    ) {
        let next_focus_key = (home.composer_focused, home.focused_id.clone());
        let focus_changed = self.last_focus_key.borrow().as_ref() != Some(&next_focus_key);
        *self.last_focus_key.borrow_mut() = Some(next_focus_key);
        *self.focused_outer_target.borrow_mut() = None;
        *self.focused_chat_target.borrow_mut() = None;

        self.render_header(home);
        self.render_composer(home, allow_composer_focus, force_authoritative);
        self.render_actions(home);
        self.render_primary_card(home);
        self.render_chats_card(home);

        if home.composer_focused != 0 {
            *self.focused_outer_target.borrow_mut() = Some(self.composer_card.clone().upcast());
        }

        if focus_changed {
            self.pending_outer_scroll
                .set(self.focused_outer_target.borrow().is_some());
            self.pending_chat_scroll
                .set(self.focused_chat_target.borrow().is_some());
            self.ensure_reveal_scheduled();
        }
    }

    fn ensure_reveal_scheduled(self: &Rc<Self>) {
        if !self.pending_outer_scroll.get() && !self.pending_chat_scroll.get() {
            return;
        }
        if self.reveal_tick_active.replace(true) {
            return;
        }
        let weak = Rc::downgrade(self);
        self.root.add_tick_callback(move |_, _| {
            let Some(inner) = weak.upgrade() else {
                return glib::ControlFlow::Break;
            };
            inner.try_reveal_focused();
            if inner.pending_outer_scroll.get() || inner.pending_chat_scroll.get() {
                glib::ControlFlow::Continue
            } else {
                inner.reveal_tick_active.set(false);
                glib::ControlFlow::Break
            }
        });
    }

    fn try_reveal_focused(&self) {
        if self.pending_chat_scroll.get() {
            let target = self.focused_chat_target.borrow().clone();
            match target {
                Some(target) => match scroll_widget_into_view(&self.chats_scroll, &target) {
                    ScrollReveal::Done { moved } => {
                        self.pending_chat_scroll.set(false);
                        if moved {
                            // Wait one frame tick so GtkViewport allocates chats_body at its new
                            // scroll offset before measuring target inside the outer viewport.
                            return;
                        }
                    }
                    ScrollReveal::Pending => return,
                },
                None => self.pending_chat_scroll.set(false),
            }
        }
        if self.pending_outer_scroll.get() {
            let target = self.focused_outer_target.borrow().clone();
            match target {
                Some(target) => {
                    if matches!(
                        scroll_widget_into_view(&self.scroller, &target),
                        ScrollReveal::Done { .. }
                    ) {
                        self.pending_outer_scroll.set(false);
                    }
                }
                None => self.pending_outer_scroll.set(false),
            }
        }
    }

    fn render_header(&self, home: &EmptyStateHome) {
        clear_box(&self.header_box);
        let title = decode_utf8(&home.title);
        let path = decode_utf8(&home.path);

        if home.place == PLACE_OUTSIDE {
            self.header_box.set_spacing(metrics::spacing::MD as i32);
            let wordmark = gtk::Label::builder()
                .label("minga")
                .valign(gtk::Align::Baseline)
                .css_classes(["minga-home-wordmark"])
                .accessible_role(gtk::AccessibleRole::Presentation)
                .build();
            let mut font = pango::FontDescription::new();
            font.set_family("Instrument Serif,serif");
            font.set_style(pango::Style::Italic);
            font.set_absolute_size(
                f64::from(metrics::home::WORDMARK_SIZE_PX) * f64::from(pango::SCALE),
            );
            let attrs = pango::AttrList::new();
            attrs.insert(pango::AttrFontDesc::new(&font));
            wordmark.set_attributes(Some(&attrs));
            self.header_box.append(&wordmark);

            if !path.is_empty() {
                let path_lbl = gtk::Label::builder()
                    .label(&path)
                    .ellipsize(pango::EllipsizeMode::Middle)
                    .single_line_mode(true)
                    .valign(gtk::Align::Baseline)
                    .css_classes(["minga-home-outside-path"])
                    .build();
                self.header_box.append(&path_lbl);
            }
            return;
        }

        self.header_box.set_spacing(metrics::spacing::LG as i32);
        // Project Home (place == 1) or Plain folder Home (place == 2)
        let icon_kind = if home.place == PLACE_FOLDER {
            ICON_FOLDER
        } else {
            ICON_PROJECT
        };
        let well = build_icon_well(
            icon_kind,
            metrics::home::HERO_WELL_SIZE_PX as i32,
            metrics::home::HERO_ICON_SIZE_PX as f64,
            "minga-home-hero-well",
        );
        self.header_box.append(&well);

        let info = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .hexpand(true)
            .build();
        let top = if self.layout_mode.get() == HomeLayoutMode::Stacked {
            gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(metrics::spacing::HAIRLINE as i32)
                .halign(gtk::Align::Start)
                .build()
        } else {
            gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .valign(gtk::Align::Center)
                .build()
        };
        let title_lbl = gtk::Label::builder()
            .label(&title)
            .xalign(0.0)
            .ellipsize(pango::EllipsizeMode::End)
            .single_line_mode(true)
            .css_classes(["minga-home-project-title"])
            .build();
        top.append(&title_lbl);

        if !path.is_empty() {
            let path_lbl = gtk::Label::builder()
                .label(&path)
                .xalign(0.0)
                .ellipsize(pango::EllipsizeMode::Middle)
                .single_line_mode(true)
                .css_classes(["minga-home-path"])
                .build();
            top.append(&path_lbl);
        }
        info.append(&top);

        if home.place == PLACE_FOLDER {
            let folder_note = decode_utf8(&home.folder_note);
            let note = if folder_note.is_empty() {
                decode_utf8(&home.status)
            } else {
                folder_note
            };
            if !note.is_empty() {
                let note_lbl = gtk::Label::builder()
                    .label(&note)
                    .xalign(0.0)
                    .ellipsize(pango::EllipsizeMode::End)
                    .single_line_mode(true)
                    .css_classes(["minga-home-folder-note"])
                    .build();
                info.append(&note_lbl);
            }
        } else {
            let branch = decode_utf8(&home.git_branch);
            let age = decode_utf8(&home.last_commit_age);
            if !branch.is_empty() || !age.is_empty() {
                let meta_row = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::SM as i32)
                    .valign(gtk::Align::Center)
                    .build();
                if !branch.is_empty() {
                    let change_text = if home.git_changed_count > 0 {
                        format!("{} changed", home.git_changed_count)
                    } else {
                        "clean".to_string()
                    };
                    meta_row.append(&build_branch_tag(&branch, None));
                    let sep = gtk::Label::builder()
                        .label("·")
                        .css_classes(["minga-home-header-meta"])
                        .build();
                    let changed_lbl = gtk::Label::builder()
                        .label(&change_text)
                        .css_classes(["minga-home-header-meta"])
                        .build();
                    meta_row.append(&sep);
                    meta_row.append(&changed_lbl);
                }
                if !age.is_empty() {
                    let sep = gtk::Label::builder()
                        .label("·")
                        .css_classes(["minga-home-header-meta"])
                        .build();
                    let age_lbl = gtk::Label::builder()
                        .label(format!("last commit {age}"))
                        .css_classes(["minga-home-header-meta"])
                        .build();
                    meta_row.append(&sep);
                    meta_row.append(&age_lbl);
                }
                info.append(&meta_row);
            } else {
                let status = decode_utf8(&home.status);
                if !status.is_empty() {
                    let status_lbl = gtk::Label::builder()
                        .label(&status)
                        .xalign(0.0)
                        .ellipsize(pango::EllipsizeMode::End)
                        .single_line_mode(true)
                        .css_classes(["minga-home-header-meta"])
                        .build();
                    info.append(&status_lbl);
                }
            }
        }
        self.header_box.append(&info);

        // Trailing header CTA: Review N files (Project Home) or Add as project (plain folder)
        let review_label = decode_utf8(&home.review_label);
        if !review_label.is_empty() {
            let review_chord = decode_utf8(&home.review_shortcut);
            let btn = build_action_button(
                &review_label,
                &review_chord,
                Some(ICON_REVIEW),
                false,
                ["minga-home-review-btn", "minga-home-review-prominent"],
            );
            let sink = self.sink.clone();
            btn.connect_clicked(move |_| {
                sink.action(review_action());
            });
            self.header_box.append(&btn);
        } else if home.place == PLACE_FOLDER {
            let chord = find_section(home, SectionId::NextActions)
                .and_then(|sec| {
                    sec.items
                        .iter()
                        .find(|it| it.id.as_slice() == ADD_PROJECT_ITEM_ID.as_bytes())
                })
                .map(|it| decode_utf8(&it.chord))
                .unwrap_or_default();
            let btn = build_action_button(
                "Add as project",
                &chord,
                None,
                false,
                ["minga-home-action", "minga-home-action-primary"],
            );
            let sink = self.sink.clone();
            btn.connect_clicked(move |_| {
                sink.action(activate_item_action(ADD_PROJECT_ITEM_ID.as_bytes()));
            });
            self.header_box.append(&btn);
        }
    }

    fn render_composer(
        &self,
        home: &EmptyStateHome,
        allow_composer_focus: bool,
        force_authoritative: bool,
    ) {
        let focused = home.composer_focused != 0;
        self.composer_focused.set(focused);
        self.composer_image_offer.set(home.composer_image_offer);
        self.has_composer_images
            .set(!home.composer_images.is_empty());
        if focused {
            self.composer_card
                .add_css_class("minga-home-composer-focused");
        } else {
            self.composer_card
                .remove_css_class("minga-home-composer-focused");
        }

        let text = decode_utf8(&home.composer_text);
        let placeholder = decode_utf8(&home.composer_placeholder);
        self.composer_placeholder.set_label(&placeholder);

        let buf = self.composer_view.buffer();
        let adopted = {
            let mut reconciler = self.composer_reconciler.borrow_mut();
            if force_authoritative {
                reconciler.reset();
            }
            reconciler.reconcile(
                home.composer_generation,
                home.composer_acknowledged_edit_seq,
                &text,
            )
        };
        if let Some(adopted) = adopted {
            *self.composer_last_adopted.borrow_mut() = adopted.clone();
            let current = buf.text(&buf.start_iter(), &buf.end_iter(), false);
            if current.as_str() != adopted {
                self.replace_composer_text(current.as_str(), &adopted);
            }
        }
        let displayed = buf.text(&buf.start_iter(), &buf.end_iter(), false);
        let displayed_empty = displayed.is_empty();
        self.composer_placeholder.set_visible(displayed_empty);
        if focused && displayed_empty {
            self.composer_placeholder
                .add_css_class("minga-home-placeholder-caret-gap");
        } else {
            self.composer_placeholder
                .remove_css_class("minga-home-placeholder-caret-gap");
        }
        let line_count = buf.line_count().max(1) as usize;
        self.composer_scroll
            .set_min_content_height(composer_height_for_lines(line_count));

        self.applying_focus.set(true);
        if focused {
            if allow_composer_focus && !self.composer_view.has_focus() {
                self.composer_view.grab_focus();
            }
        } else {
            self.composing.set(false);
            if self.composer_view.has_focus()
                && let Some(root) = self.composer_view.root()
            {
                root.set_focus(None::<&gtk::Widget>);
            }
        }
        self.applying_focus.set(false);

        // Trailing inline focus hint (`i type`) in Vim while unfocused
        clear_box(&self.composer_hint_box);
        let focus_hint = decode_utf8(&home.composer_focus_hint);
        if !focused && !focus_hint.is_empty() {
            let key_lbl = gtk::Label::builder()
                .label(&focus_hint)
                .css_classes(["minga-home-composer-hint-key"])
                .build();
            let verb_lbl = gtk::Label::builder()
                .label("type")
                .css_classes(["minga-home-composer-hint-text"])
                .build();
            self.composer_hint_box.append(&key_lbl);
            self.composer_hint_box.append(&verb_lbl);
            self.composer_hint_box.set_visible(true);
        } else {
            self.composer_hint_box.set_visible(false);
        }

        // Bottom control row: target tag + provider selector/status + circular Send button
        self.render_composer_attachments(home);
        clear_box(&self.composer_controls_box);
        let target_label = decode_utf8(&home.composer_target_label);
        let target_label = if target_label.is_empty() {
            "Scratch".to_string()
        } else {
            target_label
        };
        let is_scratch = home.composer_is_scratch != 0;
        let target_tag = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .css_classes(if is_scratch {
                vec!["minga-home-target-tag", "minga-home-target-scratch"]
            } else {
                vec!["minga-home-target-tag"]
            })
            .build();
        target_tag.append(&build_vector_icon(
            if is_scratch { ICON_FILE } else { ICON_PROJECT },
            metrics::home::SMALL_ICON_SIZE_PX as i32,
        ));
        target_tag.append(
            &gtk::Label::builder()
                .label(&target_label)
                .single_line_mode(true)
                .build(),
        );
        self.composer_controls_box.append(&target_tag);

        match provider_display(home) {
            ProviderDisplay::ConnectProvider(label) => {
                let btn = gtk::Button::builder()
                    .label(&label)
                    .css_classes(["minga-home-provider-btn", "minga-home-connect-provider"])
                    .build();
                let sink = self.sink.clone();
                btn.connect_clicked(move |_| {
                    sink.action(pick_model_action());
                });
                self.composer_controls_box.append(&btn);
            }
            ProviderDisplay::Connected(label) => {
                let btn = gtk::Button::builder()
                    .css_classes(["minga-home-provider-btn", "minga-home-provider-pill"])
                    .build();
                let content = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::SM as i32)
                    .valign(gtk::Align::Center)
                    .build();
                let dot = gtk::Box::builder()
                    .valign(gtk::Align::Center)
                    .css_classes(if home.model_label.is_empty() {
                        vec!["minga-home-provider-dot", "minga-home-provider-dot-muted"]
                    } else {
                        vec!["minga-home-provider-dot"]
                    })
                    .build();
                content.append(&dot);
                content.append(
                    &gtk::Label::builder()
                        .label(&label)
                        .single_line_mode(true)
                        .build(),
                );
                btn.set_child(Some(&content));
                let sink = self.sink.clone();
                btn.connect_clicked(move |_| {
                    sink.action(pick_model_action());
                });
                self.composer_controls_box.append(&btn);
            }
            ProviderDisplay::Installing(label) => {
                let btn = gtk::Button::builder()
                    .css_classes(["minga-home-provider-btn", "minga-home-installing"])
                    .build();
                let content = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::SM as i32)
                    .valign(gtk::Align::Center)
                    .build();
                content.append(&build_orbit_mark(
                    metrics::home::SMALL_ICON_SIZE_PX as i32,
                    "minga-role-minga",
                ));
                content.append(
                    &gtk::Label::builder()
                        .label(&label)
                        .single_line_mode(true)
                        .build(),
                );
                btn.set_child(Some(&content));
                let sink = self.sink.clone();
                btn.connect_clicked(move |_| {
                    sink.action(pick_model_action());
                });
                self.composer_controls_box.append(&btn);
            }
        }

        let spacer = gtk::Box::builder().hexpand(true).build();
        self.composer_controls_box.append(&spacer);

        let can_send = !home.composer_images.is_empty() || !displayed.trim().is_empty();
        let send_btn = gtk::Button::builder()
            .sensitive(can_send)
            .css_classes(["minga-home-send"])
            .build();
        send_btn.update_property(&[gtk::accessible::Property::Label("Send prompt")]);
        send_btn.set_child(Some(&build_send_icon()));
        let sink = self.sink.clone();
        send_btn.connect_clicked(move |_| {
            sink.action(home_surface_action(b"composer_submit", 0));
        });
        *self.send_button.borrow_mut() = Some(send_btn.clone());
        self.composer_controls_box.append(&send_btn);

        // Focused inline legend below composer
        clear_box(&self.composer_legend_box);
        if focused {
            let target_hint = composer_target_hint(home);
            let list_key = composer_list_hint_key(home);
            self.composer_legend_box
                .append(&build_legend_pair("↩", &target_hint));
            self.composer_legend_box
                .append(&build_legend_pair("⌥↩", "newline"));
            self.composer_legend_box
                .append(&build_legend_pair(list_key, "list"));
            self.composer_legend_box.set_visible(true);
        } else {
            self.composer_legend_box.set_visible(false);
        }
    }

    fn render_composer_attachments(&self, home: &EmptyStateHome) {
        clear_flowbox(&self.attachments_flow);
        if home.composer_images.is_empty() {
            self.attachments_flow.set_visible(false);
            return;
        }
        self.attachments_flow.set_visible(true);
        for image in &home.composer_images {
            let name = decode_utf8(&image.name);
            let chip = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .valign(gtk::Align::Center)
                .css_classes(["minga-home-attachment-chip"])
                .build();
            let icon = gtk::Image::builder()
                .icon_name("image-x-generic-symbolic")
                .pixel_size(12)
                .valign(gtk::Align::Center)
                .accessible_role(gtk::AccessibleRole::Presentation)
                .css_classes(["minga-home-attachment-icon"])
                .build();
            let name_label = gtk::Label::builder()
                .label(&name)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::Middle)
                .max_width_chars(24)
                .css_classes(["minga-home-attachment-name"])
                .build();
            let remove_btn = gtk::Button::builder()
                .valign(gtk::Align::Center)
                .tooltip_text(format!("Remove {name}"))
                .css_classes(["minga-home-attachment-remove"])
                .build();
            remove_btn.set_child(Some(
                &gtk::Image::builder()
                    .icon_name("window-close-symbolic")
                    .pixel_size(11)
                    .accessible_role(gtk::AccessibleRole::Presentation)
                    .build(),
            ));
            remove_btn
                .update_property(&[gtk::accessible::Property::Label(&format!("Remove {name}"))]);
            let id = image.id;
            let sink = self.sink.clone();
            remove_btn.connect_clicked(move |_| {
                sink.action(remove_composer_image_action(id));
            });

            chip.append(&icon);
            chip.append(&name_label);
            chip.append(&remove_btn);
            self.attachments_flow.insert(&chip, -1);
        }
    }

    fn render_actions(&self, home: &EmptyStateHome) {
        clear_flowbox(&self.actions_flow);
        let Some(section) = find_section(home, SectionId::NextActions) else {
            self.actions_flow.set_visible(false);
            return;
        };
        if section.items.is_empty() {
            self.actions_flow.set_visible(false);
            return;
        }
        self.actions_flow.set_visible(true);
        for item in &section.items {
            let label = decode_utf8(&item.label);
            let chord = decode_utf8(&item.chord);
            let primary = is_primary_action(home, item);
            let classes: &[&str] = if primary {
                &["minga-home-action", "minga-home-action-primary"]
            } else {
                &["minga-home-action"]
            };
            let btn = build_action_button(
                &label,
                &chord,
                None,
                primary && item.icon_kind == ICON_ADD,
                classes.iter().copied(),
            );
            let id = item.id.clone();
            let sink = self.sink.clone();
            btn.connect_clicked(move |_| {
                sink.action(activate_item_action(id.clone()));
            });
            if home.composer_focused == 0
                && !home.focused_id.is_empty()
                && item.id == home.focused_id
            {
                *self.focused_outer_target.borrow_mut() = Some(btn.clone().upcast());
            }
            self.actions_flow.insert(&btn, -1);
        }
    }

    fn render_primary_card(&self, home: &EmptyStateHome) {
        clear_box(&self.primary_header);
        clear_box(&self.primary_body);
        let section_id = if home.place == PLACE_OUTSIDE {
            SectionId::RecentProjects
        } else {
            SectionId::RecentFiles
        };
        let Some(section) = find_section(home, section_id) else {
            self.primary_card.set_visible(false);
            return;
        };
        self.primary_card.set_visible(true);

        let title = gtk::Label::builder()
            .label(decode_utf8(&section.title))
            .hexpand(true)
            .xalign(0.0)
            .css_classes(["minga-home-card-title"])
            .build();
        let count = gtk::Label::builder()
            .label(section.items.len().to_string())
            .css_classes(["minga-home-count-pill"])
            .build();
        self.primary_header.append(&title);
        self.primary_header.append(&count);

        if section.items.is_empty() {
            let empty_text = decode_utf8(&section.empty);
            let empty = gtk::Label::builder()
                .label(&empty_text)
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-home-empty"])
                .build();
            self.primary_body.append(&empty);
            return;
        }

        for item in &section.items {
            let focused = home.composer_focused == 0
                && !home.focused_id.is_empty()
                && item.id == home.focused_id;
            let row = if item.kind == ItemKind::Project {
                self.build_project_row(item, focused)
            } else {
                self.build_file_row(item, focused)
            };
            if focused {
                *self.focused_outer_target.borrow_mut() = Some(row.clone().upcast());
            }
            self.primary_body.append(&row);
        }
    }

    fn build_project_row(&self, item: &EmptyStateItem, focused: bool) -> gtk::Box {
        let btn = gtk::Button::builder()
            .hexpand(true)
            .css_classes(if focused {
                vec!["minga-home-row", "minga-home-row-focused"]
            } else if item.needs_you_count > 0 {
                vec!["minga-home-row", "minga-home-row-needs-you"]
            } else {
                vec!["minga-home-row"]
            })
            .build();

        let hbox = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::LG as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        hbox.append(&build_icon_well(
            ICON_PROJECT,
            metrics::home::ROW_WELL_SIZE_PX as i32,
            metrics::home::ROW_ICON_SIZE_PX as f64,
            "minga-home-row-well",
        ));

        let mid = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .hexpand(true)
            .build();
        let line1 = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        line1.append(
            &gtk::Label::builder()
                .label(decode_utf8(&item.label))
                .ellipsize(pango::EllipsizeMode::End)
                .single_line_mode(true)
                .css_classes(["minga-home-row-title"])
                .build(),
        );
        let branch = decode_utf8(&item.branch);
        if !branch.is_empty() {
            line1.append(&build_branch_tag(&branch, None));
            if item.changed_count > 0 {
                line1.append(
                    &gtk::Label::builder()
                        .label(format!("· {} changed", item.changed_count))
                        .single_line_mode(true)
                        .css_classes(["minga-home-row-meta"])
                        .build(),
                );
            }
        }
        if item.flags & FLAG_UNSAVED_RECOVERY != 0 {
            line1.append(
                &gtk::Label::builder()
                    .label("unsaved recovery")
                    .css_classes(["minga-home-badge", "minga-home-badge-warning"])
                    .build(),
            );
        }
        mid.append(&line1);

        let line2 = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        let path = decode_utf8(&item.detail);
        if !path.is_empty() {
            line2.append(
                &gtk::Label::builder()
                    .label(&path)
                    .ellipsize(pango::EllipsizeMode::Middle)
                    .single_line_mode(true)
                    .css_classes(["minga-home-row-path"])
                    .build(),
            );
        }
        if item.open_files_count > 0 {
            line2.append(
                &gtk::Label::builder()
                    .label(format!("· {} open", item.open_files_count))
                    .single_line_mode(true)
                    .css_classes(["minga-home-row-meta"])
                    .build(),
            );
        }
        mid.append(&line2);
        hbox.append(&mid);

        let trailing = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        for (kind, text) in project_badges(item) {
            match kind {
                ProjectBadgeKind::NeedsYou => {
                    trailing.append(&build_status_badge(STATE_NEEDS_YOU, &text));
                }
                ProjectBadgeKind::Working => {
                    trailing.append(&build_status_badge(STATE_WORKING, &text));
                }
            }
        }
        let recency = decode_utf8(&item.recency_label);
        if !recency.is_empty() {
            trailing.append(
                &gtk::Label::builder()
                    .label(&recency)
                    .single_line_mode(true)
                    .css_classes(["minga-home-row-meta"])
                    .build(),
            );
        }
        let jump = decode_utf8(&item.jump_key);
        if !jump.is_empty() {
            trailing.append(
                &gtk::Label::builder()
                    .label(&jump)
                    .xalign(1.0)
                    .css_classes(["minga-home-jump-key"])
                    .build(),
            );
        }
        hbox.append(&trailing);

        btn.set_child(Some(&hbox));
        let id = item.id.clone();
        let sink = self.sink.clone();
        btn.connect_clicked(move |_| {
            sink.action(activate_position_action(id.clone()));
        });
        self.wrap_actionable_row(btn, item.id.clone())
    }

    fn wrap_actionable_row(&self, btn: gtk::Button, item_id: Vec<u8>) -> gtk::Box {
        self.attach_row_act_menu(&btn, item_id.clone());

        let show_actions_btn = gtk::Button::builder()
            .valign(gtk::Align::Center)
            .can_focus(true)
            .focus_on_click(false)
            .tooltip_text("Show actions")
            .css_classes(["minga-home-row-actions-btn"])
            .build();
        show_actions_btn.set_widget_name("minga-home-show-actions");
        show_actions_btn.update_property(&[
            gtk::accessible::Property::Label("Show actions"),
            gtk::accessible::Property::HasPopup(true),
        ]);
        let sink = self.sink.clone();
        show_actions_btn.connect_clicked(move |_| {
            sink.action(act_menu_action(item_id.clone()));
        });

        let wrap = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .css_classes(["minga-home-row-wrap"])
            .build();
        wrap.append(&btn);
        wrap.append(&show_actions_btn);
        wrap
    }

    fn attach_row_act_menu(&self, btn: &gtk::Button, item_id: Vec<u8>) {
        let secondary = gtk::GestureClick::new();
        secondary.set_button(gdk::BUTTON_SECONDARY);
        let sink = self.sink.clone();
        let id = item_id.clone();
        secondary.connect_pressed(move |gesture, _, _, _| {
            gesture.set_state(gtk::EventSequenceState::Claimed);
            sink.action(act_menu_action(id.clone()));
        });
        btn.add_controller(secondary);

        let group = gio::SimpleActionGroup::new();
        let show_actions = gio::SimpleAction::new("show-actions", None);
        let sink = self.sink.clone();
        show_actions.connect_activate(move |_, _| {
            sink.action(act_menu_action(item_id.clone()));
        });
        group.add_action(&show_actions);
        btn.insert_action_group("home-row", Some(&group));

        if let Some(trigger) = gtk::ShortcutTrigger::parse_string("Menu|<Shift>F10") {
            let shortcuts = gtk::ShortcutController::new();
            shortcuts.add_shortcut(gtk::Shortcut::new(
                Some(trigger),
                Some(gtk::NamedAction::new("home-row.show-actions")),
            ));
            btn.add_controller(shortcuts);
        }

        btn.update_property(&[
            gtk::accessible::Property::HasPopup(true),
            gtk::accessible::Property::Description("Show actions"),
        ]);
    }

    fn build_file_row(&self, item: &EmptyStateItem, focused: bool) -> gtk::Box {
        let btn = gtk::Button::builder()
            .hexpand(true)
            .css_classes(if focused {
                vec!["minga-home-row", "minga-home-row-focused"]
            } else {
                vec!["minga-home-row"]
            })
            .build();

        let hbox = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::LG as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        hbox.append(&build_icon_well(
            ICON_FILE,
            metrics::home::ROW_WELL_SIZE_PX as i32,
            metrics::home::ROW_ICON_SIZE_PX as f64,
            "minga-home-row-well",
        ));

        let mid = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .hexpand(true)
            .build();
        let line1 = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        let name = {
            let f = decode_utf8(&item.filename);
            if f.is_empty() {
                decode_utf8(&item.label)
            } else {
                f
            }
        };
        line1.append(
            &gtk::Label::builder()
                .label(&name)
                .ellipsize(pango::EllipsizeMode::End)
                .single_line_mode(true)
                .css_classes(["minga-home-row-title"])
                .build(),
        );
        if item.flags & FLAG_PINNED != 0 {
            line1.append(
                &gtk::Label::builder()
                    .label("★")
                    .css_classes(["minga-home-row-meta"])
                    .build(),
            );
        }
        if item.flags & FLAG_MINGA_EDIT != 0 {
            line1.append(
                &gtk::Label::builder()
                    .label("Minga edit")
                    .css_classes(["minga-home-badge", "minga-home-badge-working"])
                    .build(),
            );
        }
        let git_status = decode_utf8(&item.git_status);
        if !git_status.is_empty() {
            line1.append(
                &gtk::Label::builder()
                    .label(&git_status)
                    .css_classes(["minga-home-tag"])
                    .build(),
            );
        }
        mid.append(&line1);

        let line2 = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        let dir = {
            let d = decode_utf8(&item.dir_path);
            if d.is_empty() {
                decode_utf8(&item.detail)
            } else {
                d
            }
        };
        if !dir.is_empty() {
            line2.append(
                &gtk::Label::builder()
                    .label(&dir)
                    .ellipsize(pango::EllipsizeMode::Middle)
                    .single_line_mode(true)
                    .css_classes(["minga-home-row-path"])
                    .build(),
            );
        }
        let line_hint = decode_utf8(&item.line_hint);
        if !line_hint.is_empty() {
            line2.append(
                &gtk::Label::builder()
                    .label(&line_hint)
                    .single_line_mode(true)
                    .css_classes(["minga-home-row-meta"])
                    .build(),
            );
        }
        mid.append(&line2);
        hbox.append(&mid);

        let trailing = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        if item.error_count > 0 {
            trailing.append(
                &gtk::Label::builder()
                    .label(format!("⊗ {}", item.error_count))
                    .css_classes(["minga-home-badge", "minga-home-badge-failure"])
                    .build(),
            );
        }
        let recency = {
            let r = decode_utf8(&item.recency_label);
            if r.is_empty() {
                decode_utf8(&item.meta)
            } else {
                r
            }
        };
        if !recency.is_empty() {
            trailing.append(
                &gtk::Label::builder()
                    .label(&recency)
                    .single_line_mode(true)
                    .css_classes(["minga-home-row-meta"])
                    .build(),
            );
        }
        let jump = decode_utf8(&item.jump_key);
        if !jump.is_empty() {
            trailing.append(
                &gtk::Label::builder()
                    .label(&jump)
                    .xalign(1.0)
                    .css_classes(["minga-home-jump-key"])
                    .build(),
            );
        }
        hbox.append(&trailing);

        btn.set_child(Some(&hbox));
        let id = item.id.clone();
        let sink = self.sink.clone();
        btn.connect_clicked(move |_| {
            sink.action(activate_position_action(id.clone()));
        });
        self.wrap_actionable_row(btn, item.id.clone())
    }

    fn render_chats_card(&self, home: &EmptyStateHome) {
        clear_box(&self.chats_header);
        clear_box(&self.chats_body);
        clear_box(&self.chats_footer);

        let section = find_section(home, SectionId::RecentChats);
        let title_text = section
            .map(|s| decode_utf8(&s.title))
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "Recent chats".to_string());
        self.chats_header.append(
            &gtk::Label::builder()
                .label(&title_text)
                .hexpand(true)
                .xalign(0.0)
                .css_classes(["minga-home-card-title"])
                .build(),
        );
        if let Some(pill) = section.and_then(|s| active_count_pill_text(s.active_count)) {
            self.chats_header.append(
                &gtk::Label::builder()
                    .label(&pill)
                    .css_classes(["minga-home-count-pill"])
                    .build(),
            );
        }

        let (footer_label, footer_chord, footer_id) = if let Some(sec) = section {
            let split = split_recent_chats(sec);
            if split.active.is_empty() && split.earlier.is_empty() {
                let empty_text = decode_utf8(&sec.empty);
                let empty = gtk::Label::builder()
                    .label(&empty_text)
                    .xalign(0.0)
                    .wrap(true)
                    .css_classes(["minga-home-empty"])
                    .build();
                self.chats_body.append(&empty);
            } else {
                if !split.active.is_empty() {
                    self.chats_body.append(&build_subgroup_header(
                        "ACTIVE",
                        split.active.len(),
                        false,
                    ));
                    for item in &split.active {
                        let focused = home.composer_focused == 0
                            && !home.focused_id.is_empty()
                            && item.id == home.focused_id;
                        let row = self.build_chat_row(item, focused);
                        if focused {
                            let widget: gtk::Widget = row.clone().upcast();
                            *self.focused_chat_target.borrow_mut() = Some(widget.clone());
                            *self.focused_outer_target.borrow_mut() = Some(widget);
                        }
                        self.chats_body.append(&row);
                    }
                }
                if !split.earlier.is_empty() {
                    self.chats_body.append(&build_subgroup_header(
                        "EARLIER",
                        split.earlier.len(),
                        !split.active.is_empty(),
                    ));
                    for item in &split.earlier {
                        let focused = home.composer_focused == 0
                            && !home.focused_id.is_empty()
                            && item.id == home.focused_id;
                        let row = self.build_chat_row(item, focused);
                        if focused {
                            let widget: gtk::Widget = row.clone().upcast();
                            *self.focused_chat_target.borrow_mut() = Some(widget.clone());
                            *self.focused_outer_target.borrow_mut() = Some(widget);
                        }
                        self.chats_body.append(&row);
                    }
                }
            }
            if let Some(action) = split.footer_action {
                (
                    decode_utf8(&action.label),
                    decode_utf8(&action.chord),
                    action.id.clone(),
                )
            } else {
                (
                    "All sessions".to_string(),
                    String::new(),
                    ALL_SESSIONS_ITEM_ID.as_bytes().to_vec(),
                )
            }
        } else {
            (
                "All sessions".to_string(),
                String::new(),
                ALL_SESSIONS_ITEM_ID.as_bytes().to_vec(),
            )
        };

        // Pinned 36 px footer kept visible at all widths.
        let footer_focused = is_footer_focused(home, &footer_id);
        let footer_btn = gtk::Button::builder()
            .hexpand(true)
            .css_classes(if footer_focused {
                vec!["minga-home-footer-btn", "minga-home-footer-btn-focused"]
            } else {
                vec!["minga-home-footer-btn"]
            })
            .build();
        footer_btn.update_state(&[gtk::accessible::State::Selected(Some(footer_focused))]);
        let footer_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        footer_row.append(
            &gtk::Label::builder()
                .label(&footer_label)
                .hexpand(true)
                .xalign(0.0)
                .single_line_mode(true)
                .build(),
        );
        if !footer_chord.is_empty() {
            footer_row.append(&build_shortcut_label(&footer_chord, "minga-home-shortcut"));
        }
        footer_btn.set_child(Some(&footer_row));
        let sink = self.sink.clone();
        footer_btn.connect_clicked(move |_| {
            sink.action(activate_item_action(footer_id.clone()));
        });
        if footer_focused {
            *self.focused_outer_target.borrow_mut() = Some(footer_btn.clone().upcast());
        }
        self.chats_footer.append(&footer_btn);
    }

    fn build_chat_row(&self, item: &EmptyStateItem, focused: bool) -> gtk::Box {
        let is_needs_you = item.state_code == STATE_NEEDS_YOU;
        let btn = gtk::Button::builder()
            .hexpand(true)
            .css_classes(if focused {
                vec!["minga-home-row", "minga-home-row-focused"]
            } else if is_needs_you {
                vec!["minga-home-row", "minga-home-row-needs-you"]
            } else {
                vec!["minga-home-row"]
            })
            .build();

        let vbox = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(3)
            .hexpand(true)
            .build();

        let line1 = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Start)
            .build();
        line1.append(&build_chat_state_mark(
            item.state_code,
            metrics::home::STATE_MARK_SIZE_PX as i32,
        ));
        line1.append(
            &gtk::Label::builder()
                .label(decode_utf8(&item.label))
                .hexpand(true)
                .xalign(0.0)
                .ellipsize(pango::EllipsizeMode::End)
                .single_line_mode(true)
                .css_classes(["minga-home-chat-title"])
                .build(),
        );
        let recency = decode_utf8(&item.recency_label);
        if !recency.is_empty() {
            line1.append(
                &gtk::Label::builder()
                    .label(&recency)
                    .single_line_mode(true)
                    .css_classes(["minga-home-row-meta"])
                    .build(),
            );
        }
        vbox.append(&line1);

        let snippet = {
            let s = decode_utf8(&item.snippet);
            if s.is_empty() {
                decode_utf8(&item.detail)
            } else {
                s
            }
        };
        if !snippet.is_empty() {
            let snippet_lbl = gtk::Label::builder()
                .label(&snippet)
                .xalign(0.0)
                .ellipsize(pango::EllipsizeMode::End)
                .single_line_mode(true)
                .margin_start(21)
                .css_classes(if is_needs_you {
                    vec![
                        "minga-home-chat-snippet",
                        "minga-home-chat-snippet-needs-you",
                    ]
                } else {
                    vec!["minga-home-chat-snippet"]
                })
                .build();
            vbox.append(&snippet_lbl);
        }

        let badge_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .margin_start(21)
            .margin_top(metrics::spacing::HAIRLINE as i32)
            .build();
        if let Some((code, text)) = chat_status_badge(item) {
            badge_row.append(&build_status_badge(code, &text));
        }
        let is_scratch = item.flags & FLAG_IS_SCRATCH != 0;
        let target = decode_utf8(&item.target_label);
        if is_scratch {
            badge_row.append(
                &gtk::Label::builder()
                    .label("Scratch")
                    .css_classes(["minga-home-tag", "minga-home-tag-scratch"])
                    .build(),
            );
        } else if !target.is_empty() {
            badge_row.append(
                &gtk::Label::builder()
                    .label(&target)
                    .css_classes(["minga-home-tag"])
                    .build(),
            );
        }
        if badge_row.first_child().is_some() {
            vbox.append(&badge_row);
        }

        btn.set_child(Some(&vbox));
        let id = item.id.clone();
        let sink = self.sink.clone();
        btn.connect_clicked(move |_| {
            sink.action(activate_item_action(id.clone()));
        });
        self.wrap_actionable_row(btn, item.id.clone())
    }
}

impl Surface for HomeSurface {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::EmptyState
    }

    fn widget(&self) -> gtk::Widget {
        self.inner.root.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let is_light = model
            .committed
            .theme()
            .color(ColorRole::Surface.slot())
            .is_some_and(is_light_rgb);
        if is_light {
            self.inner.root.add_css_class("minga-light-theme");
        } else {
            self.inner.root.remove_css_class("minga-light-theme");
        }

        let open = model.chrome.is_open(SurfaceKind::EmptyState);
        let Some(GuiEmptyState::Visible(home)) = model.chrome.empty_state() else {
            if self.inner.root.is_visible() {
                self.inner.root.set_visible(false);
            }
            self.inner.composing.set(false);
            self.inner.composer_focused.set(false);
            self.inner.composer_image_offer.set(0);
            self.inner.has_composer_images.set(false);
            self.inner.drop_overlay.clear();
            self.inner.clear_refusal_feedback();
            self.inner.composer_reconciler.borrow_mut().reset();
            self.inner.composer_last_adopted.borrow_mut().clear();
            self.inner.pending_outer_scroll.set(false);
            self.inner.pending_chat_scroll.set(false);
            self.inner.focused_outer_target.borrow_mut().take();
            self.inner.focused_chat_target.borrow_mut().take();
            self.inner.last_focus_key.borrow_mut().take();
            self.inner.last_home.borrow_mut().take();
            return;
        };
        if !open {
            if self.inner.root.is_visible() {
                self.inner.root.set_visible(false);
            }
            self.inner.composing.set(false);
            self.inner.composer_focused.set(false);
            self.inner.composer_image_offer.set(0);
            self.inner.has_composer_images.set(false);
            self.inner.drop_overlay.clear();
            self.inner.clear_refusal_feedback();
            self.inner.composer_reconciler.borrow_mut().reset();
            self.inner.composer_last_adopted.borrow_mut().clear();
            self.inner.pending_outer_scroll.set(false);
            self.inner.pending_chat_scroll.set(false);
            self.inner.focused_outer_target.borrow_mut().take();
            self.inner.focused_chat_target.borrow_mut().take();
            self.inner.last_focus_key.borrow_mut().take();
            return;
        }
        if !self.inner.root.is_visible() {
            self.inner.root.set_visible(true);
        }
        let overlay_owns_focus = model.chrome.picker_query_owns_focus()
            || model
                .chrome
                .new_project_modal()
                .is_some_and(|m| m.visible != 0)
            || model.chrome.onboarding().is_some_and(|o| o.visible != 0);
        let changed = self.inner.last_home.borrow().as_ref() != Some(home);
        if changed {
            let force_authoritative = self.inner.composer_over_limit.replace(false);
            self.inner
                .render_home(home, !overlay_owns_focus, force_authoritative);
            *self.inner.last_home.borrow_mut() = Some(home.clone());
        } else if self.inner.composer_over_limit.replace(false) {
            self.inner.render_composer(home, !overlay_owns_focus, true);
        }
    }
}

fn build_subgroup_header(label: &str, count: usize, spaced_top: bool) -> gtk::Box {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .css_classes(if spaced_top {
            vec!["minga-home-subgroup", "minga-home-subgroup-spaced"]
        } else {
            vec!["minga-home-subgroup"]
        })
        .build();
    row.append(
        &gtk::Label::builder()
            .label(label)
            .hexpand(true)
            .xalign(0.0)
            .build(),
    );
    row.append(&gtk::Label::builder().label(count.to_string()).build());
    row
}

fn build_legend_pair(key: &str, verb: &str) -> gtk::Box {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .build();
    let key_lbl = gtk::Label::builder()
        .label(key)
        .single_line_mode(true)
        .css_classes(["minga-home-legend-key"])
        .build();
    row.append(&key_lbl);
    row.append(&gtk::Label::builder().label(verb).build());
    row
}

fn build_action_button<'a>(
    label: &str,
    chord: &str,
    icon_kind: Option<u8>,
    show_plus: bool,
    classes: impl IntoIterator<Item = &'a str>,
) -> gtk::Button {
    let btn = gtk::Button::builder()
        .css_classes(classes.into_iter().collect::<Vec<_>>())
        .build();
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .valign(gtk::Align::Center)
        .build();
    let lead = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .valign(gtk::Align::Center)
        .build();
    if show_plus {
        lead.append(
            &gtk::Label::builder()
                .label("+")
                .css_classes(["minga-home-action-plus"])
                .build(),
        );
    } else if let Some(kind) = icon_kind {
        lead.append(&build_vector_icon(
            kind,
            metrics::home::SMALL_ICON_SIZE_PX as i32,
        ));
    }
    lead.append(
        &gtk::Label::builder()
            .label(label)
            .single_line_mode(true)
            .build(),
    );
    row.append(&lead);
    if !chord.is_empty() {
        row.append(&build_shortcut_label(chord, "minga-home-shortcut"));
    }
    btn.set_child(Some(&row));
    btn
}

fn build_shortcut_label(chord: &str, mono_class: &str) -> gtk::Box {
    build_shortcut_label_with_mod_class(chord, mono_class, "minga-home-shortcut-mod")
}

fn build_shortcut_label_with_mod_class(chord: &str, mono_class: &str, mod_class: &str) -> gtk::Box {
    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::home::MODIFIER_GAP_PX as i32)
        .valign(gtk::Align::Center)
        .build();
    for seg in shortcut_segments(chord) {
        match seg {
            ShortcutSegment::ModifierGlyphs(glyphs) => {
                for ch in glyphs {
                    let lbl = gtk::Label::builder()
                        .label(ch.to_string())
                        .single_line_mode(true)
                        .css_classes([mod_class])
                        .build();
                    container.append(&lbl);
                }
            }
            ShortcutSegment::Mono(text) => {
                let lbl = gtk::Label::builder()
                    .label(&text)
                    .single_line_mode(true)
                    .css_classes([mono_class])
                    .build();
                container.append(&lbl);
            }
        }
    }
    container
}

fn build_branch_tag(branch: &str, changed_count: Option<u32>) -> gtk::Box {
    let tag = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .css_classes(["minga-home-tag"])
        .build();
    tag.append(&build_vector_icon(ICON_GIT, 11));
    tag.append(
        &gtk::Label::builder()
            .label(branch)
            .single_line_mode(true)
            .build(),
    );
    if let Some(count) = changed_count {
        tag.append(
            &gtk::Label::builder()
                .label(format!("· {count}"))
                .single_line_mode(true)
                .build(),
        );
    }
    tag
}

fn build_status_badge(state_code: u8, text: &str) -> gtk::Box {
    let class = match state_code {
        STATE_NEEDS_YOU => "minga-home-badge-needs-you",
        STATE_WORKING => "minga-home-badge-working",
        STATE_DONE => "minga-home-badge-done",
        _ => "minga-home-count-pill",
    };
    let badge = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing((metrics::spacing::XS + 1) as i32)
        .valign(gtk::Align::Center)
        .css_classes(["minga-home-badge", class])
        .build();
    badge.append(&build_chat_state_mark(
        state_code,
        metrics::home::BADGE_MARK_SIZE_PX as i32,
    ));
    badge.append(
        &gtk::Label::builder()
            .label(text)
            .single_line_mode(true)
            .build(),
    );
    badge
}

fn build_chat_state_mark(state_code: u8, size: i32) -> gtk::Widget {
    match state_code {
        STATE_WORKING => {
            let mark = build_orbit_mark(size, "minga-role-minga");
            mark.upcast()
        }
        STATE_NEEDS_YOU => {
            let area = gtk::DrawingArea::builder()
                .content_width(size)
                .content_height(size)
                .valign(gtk::Align::Center)
                .accessible_role(gtk::AccessibleRole::Presentation)
                .css_classes(["minga-role-needs_you"])
                .build();
            area.set_draw_func(move |widget, cr, w, h| {
                let c = widget.color();
                let (cx, cy) = (f64::from(w) / 2.0, f64::from(h) / 2.0);
                let r = cx.min(cy);
                cr.set_source_rgba(
                    f64::from(c.red()),
                    f64::from(c.green()),
                    f64::from(c.blue()),
                    f64::from(c.alpha()) * 0.25,
                );
                cr.arc(cx, cy, r * 0.78, 0.0, TAU);
                let _ = cr.fill();
                cr.set_source_rgba(
                    f64::from(c.red()),
                    f64::from(c.green()),
                    f64::from(c.blue()),
                    f64::from(c.alpha()),
                );
                cr.arc(cx, cy, r * 0.44, 0.0, TAU);
                let _ = cr.fill();
            });
            area.upcast()
        }
        STATE_DONE => {
            let area = gtk::DrawingArea::builder()
                .content_width(size)
                .content_height(size)
                .valign(gtk::Align::Center)
                .accessible_role(gtk::AccessibleRole::Presentation)
                .css_classes(["minga-role-done"])
                .build();
            area.set_draw_func(move |widget, cr, w, h| {
                let c = widget.color();
                let (cx, cy) = (f64::from(w) / 2.0, f64::from(h) / 2.0);
                let r = cx.min(cy) * 0.46;
                cr.set_source_rgba(
                    f64::from(c.red()),
                    f64::from(c.green()),
                    f64::from(c.blue()),
                    f64::from(c.alpha()),
                );
                cr.arc(cx, cy, r, 0.0, TAU);
                let _ = cr.fill();
            });
            area.upcast()
        }
        _ => build_vector_icon(ICON_CHAT, size).upcast(),
    }
}

/// Builds a spinning orbit mark (`minga` role), falling back to a static ring when `gtk-enable-animations` is false (`style::motion::reduce_motion()`).
pub(crate) fn build_orbit_mark(size: i32, role_class: &str) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes([role_class])
        .build();
    let angle = Rc::new(Cell::new(0.0_f64));
    if !style::motion::reduce_motion() {
        let angle_tick = Rc::clone(&angle);
        area.add_tick_callback(move |widget, clock| {
            if style::motion::reduce_motion() {
                angle_tick.set(0.0);
                widget.queue_draw();
                return glib::ControlFlow::Break;
            }
            let phase = (clock.frame_time().rem_euclid(1_000_000) as f64) / 1_000_000.0;
            angle_tick.set(phase * TAU);
            widget.queue_draw();
            glib::ControlFlow::Continue
        });
    }
    let angle_draw = Rc::clone(&angle);
    area.set_draw_func(move |widget, cr, w, h| {
        let c = widget.color();
        let (r, g, b, a) = (
            f64::from(c.red()),
            f64::from(c.green()),
            f64::from(c.blue()),
            f64::from(c.alpha()),
        );
        let (cx, cy) = (f64::from(w) / 2.0, f64::from(h) / 2.0);
        let radius = cx.min(cy) * 0.72;
        cr.set_line_width(1.6);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_source_rgba(r, g, b, a * 0.30);
        cr.arc(cx, cy, radius, 0.0, TAU);
        let _ = cr.stroke();
        cr.set_source_rgba(r, g, b, a);
        let start = -FRAC_PI_2 + angle_draw.get();
        let end = start + TAU * 0.25;
        cr.arc(cx, cy, radius, start, end);
        let _ = cr.stroke();
    });
    area
}

fn build_icon_well(icon_kind: u8, well_size: i32, icon_size: f64, class: &str) -> gtk::Box {
    let well = gtk::Box::builder()
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .width_request(well_size)
        .height_request(well_size)
        .css_classes([class])
        .build();
    let icon = build_vector_icon(icon_kind, icon_size.round() as i32);
    icon.set_hexpand(true);
    icon.set_vexpand(true);
    well.append(&icon);
    well
}

fn build_send_icon() -> gtk::DrawingArea {
    let size = metrics::home::SMALL_ICON_SIZE_PX as i32;
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let c = widget.color();
        cr.set_source_rgba(
            f64::from(c.red()),
            f64::from(c.green()),
            f64::from(c.blue()),
            f64::from(c.alpha()),
        );
        let sx = f64::from(w) / 16.0;
        let sy = f64::from(h) / 16.0;
        cr.set_line_width(2.0 * sx.min(sy));
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(8.0 * sx, 12.5 * sy);
        cr.line_to(8.0 * sx, 3.5 * sy);
        cr.move_to(4.0 * sx, 7.2 * sy);
        cr.line_to(8.0 * sx, 3.2 * sy);
        cr.line_to(12.0 * sx, 7.2 * sy);
        let _ = cr.stroke();
    });
    area
}

fn build_vector_icon(icon_kind: u8, size: i32) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size)
        .content_height(size)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(move |widget, cr, w, h| {
        let c = widget.color();
        let (r, g, b, a) = (
            f64::from(c.red()),
            f64::from(c.green()),
            f64::from(c.blue()),
            f64::from(c.alpha()),
        );
        cr.set_source_rgba(r, g, b, a);
        let sx = f64::from(w) / 16.0;
        let sy = f64::from(h) / 16.0;
        cr.set_line_width(1.35 * sx.min(sy));
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        match icon_kind {
            ICON_PROJECT => {
                cr.move_to(8.4 * sx, 1.8 * sy);
                cr.curve_to(6.0 * sx, 4.3 * sy, 4.0 * sx, 7.2 * sy, 4.0 * sx, 9.7 * sy);
                cr.curve_to(
                    4.0 * sx,
                    12.4 * sy,
                    5.8 * sx,
                    14.2 * sy,
                    8.2 * sx,
                    14.2 * sy,
                );
                cr.curve_to(
                    10.6 * sx,
                    14.2 * sy,
                    12.2 * sx,
                    12.5 * sy,
                    12.2 * sx,
                    10.2 * sy,
                );
                cr.curve_to(12.2 * sx, 8.0 * sy, 10.6 * sx, 6.2 * sy, 9.6 * sx, 4.6 * sy);
                cr.close_path();
                let _ = cr.stroke();
            }
            ICON_FOLDER => {
                cr.move_to(2.5 * sx, 4.0 * sy);
                cr.line_to(6.5 * sx, 4.0 * sy);
                cr.line_to(8.0 * sx, 5.5 * sy);
                cr.line_to(13.5 * sx, 5.5 * sy);
                cr.line_to(13.5 * sx, 12.5 * sy);
                cr.line_to(2.5 * sx, 12.5 * sy);
                cr.close_path();
                let _ = cr.stroke();
            }
            ICON_GIT => {
                cr.arc(4.5 * sx, 3.8 * sy, 1.7 * sx, 0.0, TAU);
                let _ = cr.stroke();
                cr.arc(4.5 * sx, 12.2 * sy, 1.7 * sx, 0.0, TAU);
                let _ = cr.stroke();
                cr.arc(11.5 * sx, 6.2 * sy, 1.7 * sx, 0.0, TAU);
                let _ = cr.stroke();
                cr.move_to(4.5 * sx, 5.5 * sy);
                cr.line_to(4.5 * sx, 10.5 * sy);
                cr.move_to(11.5 * sx, 7.9 * sy);
                cr.curve_to(
                    11.5 * sx,
                    10.2 * sy,
                    8.5 * sx,
                    10.2 * sy,
                    4.5 * sx,
                    10.2 * sy,
                );
                let _ = cr.stroke();
            }
            ICON_CHAT => {
                cr.rectangle(3.0 * sx, 3.2 * sy, 10.0 * sx, 7.5 * sy);
                let _ = cr.stroke();
                cr.move_to(6.5 * sx, 10.7 * sy);
                cr.line_to(4.5 * sx, 13.0 * sy);
                cr.line_to(4.5 * sx, 10.7 * sy);
                let _ = cr.stroke();
            }
            ICON_REVIEW => {
                cr.rectangle(3.0 * sx, 3.0 * sy, 10.0 * sx, 10.0 * sy);
                let _ = cr.stroke();
                cr.move_to(5.5 * sx, 8.0 * sy);
                cr.line_to(10.5 * sx, 8.0 * sy);
                cr.move_to(8.0 * sx, 5.5 * sy);
                cr.line_to(8.0 * sx, 10.5 * sy);
                let _ = cr.stroke();
            }
            _ => {
                cr.move_to(4.0 * sx, 2.5 * sy);
                cr.line_to(9.8 * sx, 2.5 * sy);
                cr.line_to(12.5 * sx, 5.2 * sy);
                cr.line_to(12.5 * sx, 13.5 * sy);
                cr.line_to(4.0 * sx, 13.5 * sy);
                cr.close_path();
                let _ = cr.stroke();
                cr.move_to(6.0 * sx, 8.0 * sy);
                cr.line_to(10.5 * sx, 8.0 * sy);
                cr.move_to(6.0 * sx, 10.5 * sy);
                cr.line_to(9.2 * sx, 10.5 * sy);
                let _ = cr.stroke();
            }
        }
    });
    area
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn collapse_breakpoint_is_exact_840_pane_width() {
        assert_eq!(layout_mode_for_width(1200), HomeLayoutMode::TwoColumn);
        assert_eq!(layout_mode_for_width(840), HomeLayoutMode::TwoColumn);
        assert_eq!(layout_mode_for_width(839), HomeLayoutMode::Stacked);
        assert_eq!(layout_mode_for_width(480), HomeLayoutMode::Stacked);
    }

    #[test]
    fn recent_chats_split_keeps_all_sessions_in_footer() {
        let section = EmptyStateSection {
            section_id: SectionId::RecentChats,
            title: b"Recent chats".to_vec(),
            empty: b"No conversations yet.".to_vec(),
            active_count: 1,
            items: vec![
                EmptyStateItem {
                    kind: ItemKind::RecentChat,
                    id: b"task-1".to_vec(),
                    label: b"Active task".to_vec(),
                    group: GROUP_ACTIVE,
                    state_code: STATE_WORKING,
                    ..EmptyStateItem::default()
                },
                EmptyStateItem {
                    kind: ItemKind::RecentChat,
                    id: b"task-2".to_vec(),
                    label: b"Older task".to_vec(),
                    group: GROUP_EARLIER,
                    state_code: STATE_DONE,
                    meta: b"2 to review".to_vec(),
                    ..EmptyStateItem::default()
                },
                EmptyStateItem {
                    kind: ItemKind::Action,
                    id: ALL_SESSIONS_ITEM_ID.as_bytes().to_vec(),
                    label: b"All sessions".to_vec(),
                    chord: b"SPC '".to_vec(),
                    icon_kind: ICON_SESSIONS,
                    ..EmptyStateItem::default()
                },
            ],
        };
        let split = split_recent_chats(&section);
        assert_eq!(split.active.len(), 1);
        assert_eq!(split.earlier.len(), 1);
        assert_eq!(
            split.footer_action.map(|a| a.id.as_slice()),
            Some(ALL_SESSIONS_ITEM_ID.as_bytes())
        );
        assert_eq!(
            chat_status_badge(split.earlier[0]),
            Some((STATE_DONE, "2 to review".to_string()))
        );
        assert_eq!(active_count_pill_text(0), None);
        assert_eq!(active_count_pill_text(2), Some("2 active".to_string()));
    }

    #[test]
    fn provider_display_covers_none_connected_and_installing() {
        let none_home = EmptyStateHome {
            provider_status: PROVIDER_NONE,
            ..EmptyStateHome::default()
        };
        assert_eq!(
            provider_display(&none_home),
            ProviderDisplay::ConnectProvider("Connect provider ›".to_string())
        );
        assert_eq!(
            pick_model_action(),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: b"pick_model".to_vec(),
                row_id: 0,
            }
        );

        let connected_home = EmptyStateHome {
            provider_status: PROVIDER_CONNECTED,
            model_label: b"Sonnet 5".to_vec(),
            thinking_label: b"Low".to_vec(),
            ..EmptyStateHome::default()
        };
        assert_eq!(
            provider_display(&connected_home),
            ProviderDisplay::Connected("Sonnet 5 · Low ▾".to_string())
        );

        let installing_home = EmptyStateHome {
            provider_status: PROVIDER_INSTALLING,
            installing_label: "Installing 2 extensions…".as_bytes().to_vec(),
            ..EmptyStateHome::default()
        };
        assert_eq!(
            provider_display(&installing_home),
            ProviderDisplay::Installing("Installing 2 extensions…".to_string())
        );
    }

    #[test]
    fn project_rows_show_both_needs_you_and_working_badges_when_nonzero() {
        let item = EmptyStateItem {
            kind: ItemKind::Project,
            needs_you_count: 1,
            working_count: 2,
            ..EmptyStateItem::default()
        };
        assert_eq!(
            project_badges(&item),
            vec![
                (ProjectBadgeKind::NeedsYou, "1 needs you".to_string()),
                (ProjectBadgeKind::Working, "2 working".to_string()),
            ]
        );
        let quiet = EmptyStateItem {
            kind: ItemKind::Project,
            ..EmptyStateItem::default()
        };
        assert!(project_badges(&quiet).is_empty());
    }

    #[test]
    fn linux_cua_shortcuts_split_modifiers_with_zero_command_glyphs() {
        let linux_chords = ["⌃⇧N", "⌃P", "⌃⇧R", "⌃B"];
        for chord in linux_chords {
            assert!(
                !chord.contains('⌘'),
                "Linux chord must not contain ⌘: {chord}"
            );
        }
        assert_eq!(
            shortcut_segments("⌃⇧N"),
            vec![
                ShortcutSegment::ModifierGlyphs(vec!['⌃', '⇧']),
                ShortcutSegment::Mono("N".to_string()),
            ]
        );
        let cua_home = EmptyStateHome {
            sections: vec![EmptyStateSection {
                section_id: SectionId::NextActions,
                items: vec![EmptyStateItem {
                    kind: ItemKind::Action,
                    chord: "⌃⇧N".as_bytes().to_vec(),
                    ..EmptyStateItem::default()
                }],
                ..EmptyStateSection::default()
            }],
            ..EmptyStateHome::default()
        };
        assert!(is_cua_home(&cua_home));
        assert_eq!(composer_list_hint_key(&cua_home), "Tab / esc");
        assert!(!composer_list_hint_key(&cua_home).contains('⌘'));
        assert!(!composer_target_hint(&cua_home).contains('⌘'));

        let vim_home = EmptyStateHome {
            sections: vec![EmptyStateSection {
                section_id: SectionId::NextActions,
                items: vec![EmptyStateItem {
                    kind: ItemKind::Action,
                    chord: b"SPC p n".to_vec(),
                    ..EmptyStateItem::default()
                }],
                ..EmptyStateSection::default()
            }],
            ..EmptyStateHome::default()
        };
        assert!(!is_cua_home(&vim_home));
        assert_eq!(composer_list_hint_key(&vim_home), "esc");
    }

    #[test]
    fn composer_height_clamps_between_two_and_six_lines() {
        assert_eq!(composer_height_for_lines(0), 58);
        assert_eq!(composer_height_for_lines(1), 58);
        assert_eq!(composer_height_for_lines(2), 58);
        assert_eq!(composer_height_for_lines(3), 79);
        assert_eq!(composer_height_for_lines(6), 142);
        assert_eq!(composer_height_for_lines(12), 142);
    }

    #[test]
    fn next_scroll_offset_reveals_below_and_above_viewport() {
        // Below the current viewport -> scroll down so bottom aligns with page bottom.
        assert_eq!(
            next_scroll_offset(0.0, 440.0, 900.0, 720.0, 756.0),
            Some(316.0)
        );
        // Already visible -> no change.
        assert_eq!(next_scroll_offset(316.0, 440.0, 900.0, 720.0, 756.0), None);
        // Above the current viewport -> scroll up so top aligns with page top.
        assert_eq!(
            next_scroll_offset(316.0, 440.0, 900.0, 100.0, 136.0),
            Some(100.0)
        );
        // Stale upper before GTK allocation catches up -> wait before scrolling.
        assert_eq!(next_scroll_offset(0.0, 440.0, 440.0, 720.0, 756.0), None);
    }

    #[test]
    fn footer_focus_requires_list_focus_matching_footer_id() {
        let mut home = EmptyStateHome {
            composer_focused: 0,
            focused_id: ALL_SESSIONS_ITEM_ID.as_bytes().to_vec(),
            ..EmptyStateHome::default()
        };
        assert!(is_footer_focused(&home, ALL_SESSIONS_ITEM_ID.as_bytes()));

        home.composer_focused = 1;
        assert!(!is_footer_focused(&home, ALL_SESSIONS_ITEM_ID.as_bytes()));

        home.composer_focused = 0;
        home.focused_id = b"recent-1".to_vec();
        assert!(!is_footer_focused(&home, ALL_SESSIONS_ITEM_ID.as_bytes()));

        home.focused_id.clear();
        assert!(!is_footer_focused(&home, ALL_SESSIONS_ITEM_ID.as_bytes()));
    }

    #[test]
    fn outbound_action_builders_match_wire_variants() {
        assert_eq!(
            activate_item_action(ALL_SESSIONS_ITEM_ID.as_bytes()),
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: b"activate_item".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: ALL_SESSIONS_ITEM_ID.as_bytes().to_vec(),
            }
        );
        assert_eq!(
            review_action(),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: b"review".to_vec(),
                row_id: 0,
            }
        );
        assert_eq!(
            pick_model_action(),
            GuiAction::SurfaceAction {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: b"pick_model".to_vec(),
                row_id: 0,
            }
        );
        assert_eq!(
            act_menu_action(b"project-1"),
            GuiAction::SurfaceActionPayload {
                surface_id: SURFACE_EMPTY_STATE,
                offer: SINGLETON_OFFER,
                action_id: b"act_menu".to_vec(),
                row_id: 0,
                aux_id: 0,
                payload: b"project-1".to_vec(),
            }
        );
    }

    #[test]
    fn outbound_composer_change_keeps_supported_drafts_and_flags_oversized_input() {
        let ok_draft = "a".repeat(MAX_COMPOSER_BYTES);
        assert_eq!(
            outbound_composer_change_bytes(&ok_draft),
            (ok_draft.as_bytes().to_vec(), false)
        );

        let over_limit = "λ".repeat(40_000);
        let (wire_bytes, over) = outbound_composer_change_bytes(&over_limit);
        assert!(over);
        assert!(wire_bytes.len() > MAX_COMPOSER_BYTES);
        assert!(wire_bytes.len() <= u16::MAX as usize);
        assert!(std::str::from_utf8(&wire_bytes).is_ok());
    }
}
