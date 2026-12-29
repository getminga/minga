//! C ABI entry points for `minga-macos-core`.
//!
//! All `unsafe` code in this crate is confined to this module, with explicit
//! `// SAFETY:` comments and `std::panic::catch_unwind` guards at every FFI
//! boundary so panics never unwind across C/Swift frames.

#![allow(unsafe_code)]

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::slice;
use std::sync::Arc;

use minga_frontend_core::authorship::Authorship;
use minga_frontend_core::columns::checked_text;
use minga_frontend_core::effects::{file_location_path, suggested_path};
use minga_frontend_core::{Chrome, CommitOwner, Effect, QuitPhase};
use minga_model::connection::{StructuralWeight, TransactionLimits};
use minga_model::pure::rows::StoreMode;
use minga_model::window::Window;
use minga_wire::generated::enums::ApplicationQuitOutcome;
use minga_wire::generated::messages::Rect;
use minga_wire::generated::opcodes;
use minga_wire::hand::application_quit_response::ApplicationQuitResponse;

use crate::encode::{
    default_macos_capabilities, encode_key_packet4, encode_mouse_packet4, encode_packet4,
    encode_paste_packet4, encode_ready_packet4, encode_ready_with_epoch_packet4,
    encode_resize_packet4, frame_packet4, make_capabilities,
};
use crate::outbound::{OutboundSlots, build as build_outbound};
use crate::quit::QuitDirectives;
use crate::state::{MingaCore, SettleStep, SettledStatus, Settlement};
use crate::stream::{PacketAssembler, StreamError};
use minga_model::connection::Delivery;

mod overlays;
pub use overlays::*;
mod status_bar;
pub use status_bar::*;
mod agent;
pub use agent::*;
mod popups;
pub use popups::*;
mod sidebar;
pub use sidebar::*;
mod drawers;
mod editor;
mod popover_cards;
pub use drawers::*;
pub use editor::*;
pub use popover_cards::*;
mod shell;
pub use shell::*;
mod extensions;
pub use extensions::*;
mod conversation;
pub use conversation::*;
mod transcript;
pub use transcript::*;
mod prepared;
pub use prepared::*;

/// Opaque FFI handle wrapping `MingaCore`.
pub struct MingaCoreHandle(MingaCore);

/// Owned byte buffer returned by outbound encoders and queue drains.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaByteBuffer {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
}

/// Result summary populated by `minga_core_feed_bytes`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaFeedStatus {
    pub ok: bool,
    pub revision: u64,
    pub frames_committed: u32,
    pub frames_rejected: u32,
    pub last_applied_generation: u32,
    pub last_applied_frame_seq: u32,
    pub shutdown_requested: bool,
    pub protocol_error: bool,
}

/// Committed frame identity (generation and sequence).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaFrameIdentity {
    pub has_identity: bool,
    pub generation: u32,
    pub frame_seq: u32,
}

/// Summary of key RGB colors (0xRRGGBB) from the committed theme and window background.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaThemeSummary {
    pub has_theme: bool,
    pub editor_bg: u32,
    pub editor_fg: u32,
    pub accent: u32,
    pub selection_bg: u32,
    pub gutter_fg: u32,
    pub gutter_current_fg: u32,
    pub has_window_bg: bool,
    pub window_bg: u32,
}

/// Active primary font configuration and line spacing.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaFontConfig {
    pub has_font: bool,
    pub family_ptr: *const u8,
    pub family_len: usize,
    pub size: u16,
    pub weight: u8,
    pub ligatures: bool,
    pub line_spacing_x100: u16,
}

impl Default for MingaFontConfig {
    fn default() -> Self {
        Self {
            has_font: false,
            family_ptr: ptr::null(),
            family_len: 0,
            size: 0,
            weight: 2,
            ligatures: false,
            line_spacing_x100: 100,
        }
    }
}

/// Cell-grid rectangle matching wire `Rect`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaRect {
    pub row: u16,
    pub col: u16,
    pub width: u16,
    pub height: u16,
}

impl From<&Rect> for MingaRect {
    fn from(r: &Rect) -> Self {
        Self {
            row: r.row,
            col: r.col,
            width: r.width,
            height: r.height,
        }
    }
}

/// Metadata for one committed editor window.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaWindowMeta {
    pub window_id: u16,
    pub content_epoch: u32,
    pub store_mode: u8,
    pub active: bool,
    pub has_geometry: bool,
    pub total_rect: MingaRect,
    pub content_rect: MingaRect,
    pub text_rect: MingaRect,
    pub gutter_rect: MingaRect,
    pub clip_rect: MingaRect,
    pub viewport_rows: u16,
    pub viewport_cols: u16,
    pub viewport_top: u32,
    pub viewport_left: u16,
    pub viewport_total_lines: u32,
    pub viewport_visual_row_offset: u32,
    pub viewport_total_visual_rows: u32,
    pub line_number_width: u16,
    pub sign_col_width: u16,
    pub cursor_visible: bool,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub cursor_shape: u8,
    pub scroll_left: u16,
    pub row_count: usize,
    pub has_anchor: bool,
    pub anchor_row: u64,
    pub anchor_line: u64,
}

/// Zero-copy view of one committed row inside a window's store.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaWindowRowView {
    pub text_ptr: *const u8,
    pub text_len: usize,
    pub row_type: u8,
    pub row_id: u64,
    pub buf_line: u32,
    pub content_hash: u32,
    pub source_lines: u32,
    pub span_count: usize,
    pub inline_object_count: usize,
}

impl Default for MingaWindowRowView {
    fn default() -> Self {
        Self {
            text_ptr: ptr::null(),
            text_len: 0,
            row_type: 0,
            row_id: 0,
            buf_line: 0,
            content_hash: 0,
            source_lines: 0,
            span_count: 0,
            inline_object_count: 0,
        }
    }
}

/// One highlight span on a window row.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaRowSpan {
    pub start_col: u16,
    pub end_col: u16,
    pub fg: u32,
    pub bg: u32,
    pub attrs: u8,
    pub font_weight: u8,
    pub font_id: u8,
}

/// Chrome summary published alongside the committed model (`minga-frontend-core::Chrome`).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaChromeSummary {
    pub has_focus_owner: bool,
    pub focus_surface: u8,
    pub focus_responder: u8,
    pub focus_window_id: u32,
    pub focus_generation: u32,
    pub commit_owner_kind: u8,
    pub has_commit_owner_window_id: bool,
    pub commit_owner_window_id: u16,
    pub has_commit_owner_presentation_id: bool,
    pub commit_owner_presentation_id: u64,
    pub commit_owner_aux_id: u64,
    pub has_cursor_animation: bool,
    pub cursor_animation_enabled: bool,
    pub line_spacing_x100: u16,
    pub last_input_seq: u32,
    pub needs_you_count: u16,
    pub open_surfaces_mask: u32,
}

/// Per-window chrome metadata.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaWindowChromeMeta {
    pub has_gutter: bool,
    pub gutter_active: bool,
    pub line_number_width: u16,
    pub sign_col_width: u16,
    pub line_number_style: u8,
    pub has_cursor_line: bool,
    pub cursor_line: u32,
    pub gutter_entry_count: usize,
    pub has_authorship: bool,
    pub has_indent_guides: bool,
    pub has_presentation_id: bool,
    pub presentation_id: u64,
    pub accessibility_generation: u64,
}

/// Resolved authorship strand for one source line in a window.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAuthorshipStrand {
    pub role: u8,
    pub unit: u64,
    pub first_line: u32,
    pub first_column: u32,
    pub last_line: u32,
    pub is_head: bool,
    pub shared_with_user: bool,
}

/// Queued post-frame or out-of-band effect returned by `minga_core_take_effect`. `payload_buf` is used only by an extension runtime message (kind 11), whose extension id and channel are `text_buf` and `detail_buf`; `u64_arg` and `u64_aux` only by a presentation operation (kind 14), as its operation id and target token. The header documents what each kind puts in each field.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaCoreEffect {
    pub kind: u8,
    pub u32_arg: u32,
    pub u32_aux: u32,
    pub text_buf: MingaByteBuffer,
    pub detail_buf: MingaByteBuffer,
    pub payload_buf: MingaByteBuffer,
    pub u64_arg: u64,
    pub u64_aux: u64,
}

/// Frontend capabilities sent in `ready`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaCapabilities {
    pub frontend_type: u8,
    pub color_depth: u8,
    pub unicode_width: u8,
    pub image_support: u8,
    pub float_support: u8,
    pub text_rendering: u8,
    pub semantic_ui: u8,
    pub resource_policy_version: u8,
    pub max_frame_bytes: u32,
    pub max_frame_commands: u32,
    pub max_window_rows: u32,
    pub has_v3: bool,
    pub platform: u8,
    pub presentation_boundary: u8,
    pub focus_evidence: u8,
}

/// A borrowed byte slice passed into an encoder. `ptr` may be NULL only when `len` is 0.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaBytes {
    pub ptr: *const u8,
    pub len: usize,
}

/// C-ABI descriptor for one frontend-to-BEAM message, read by `crate::outbound::build`, which documents which slot holds which field for every message.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaOutboundMessage {
    pub opcode: u8,
    pub action: u8,
    pub kind: u8,
    pub u8_0: u8,
    pub u8_1: u8,
    pub u8_2: u8,
    pub u8_3: u8,
    pub flag_0: bool,
    pub flag_1: bool,
    pub flag_2: bool,
    pub u16_0: u16,
    pub u16_1: u16,
    pub u16_2: u16,
    pub u16_3: u16,
    pub i32_0: i32,
    pub i32_1: i32,
    pub u32_0: u32,
    pub u32_1: u32,
    pub u32_2: u32,
    pub u32_3: u32,
    pub u32_4: u32,
    pub u32_5: u32,
    pub u64_0: u64,
    pub u64_1: u64,
    pub u64_2: u64,
    pub u64_3: u64,
    pub bytes_0: MingaBytes,
    pub bytes_1: MingaBytes,
    pub bytes_2: MingaBytes,
    pub bytes_3: MingaBytes,
    pub list_ptr: *const MingaBytes,
    pub list_len: usize,
}

fn into_byte_buffer(mut vec: Vec<u8>) -> MingaByteBuffer {
    if vec.is_empty() {
        return MingaByteBuffer::default();
    }
    let ptr = vec.as_mut_ptr();
    let len = vec.len();
    let cap = vec.capacity();
    std::mem::forget(vec);
    MingaByteBuffer { ptr, len, cap }
}

/// Converts a C `(ptr, len)` byte pair to a Rust slice.
///
/// # Safety
/// If `len > 0`, `ptr` must be valid for reads of `len` bytes for the duration of `'a`.
unsafe fn bytes_from_raw<'a>(ptr: *const u8, len: usize) -> Option<&'a [u8]> {
    if len == 0 {
        return Some(&[]);
    }
    if ptr.is_null() {
        return None;
    }
    // SAFETY: Caller guarantees `ptr` is non-null and valid for `len` bytes for `'a`.
    Some(unsafe { slice::from_raw_parts(ptr, len) })
}

fn build_window_meta(window: &Window, active_id: Option<u16>) -> MingaWindowMeta {
    let store_mode = match window.mode() {
        StoreMode::Windowed => 0,
        StoreMode::Resident => 1,
        StoreMode::ResidentWrapped => 2,
    };
    let cursor = window.cursor();
    let (
        has_geometry,
        total_rect,
        content_rect,
        text_rect,
        gutter_rect,
        clip_rect,
        viewport_rows,
        viewport_cols,
        viewport_top,
        viewport_left,
        viewport_total_lines,
        viewport_visual_row_offset,
        viewport_total_visual_rows,
        line_number_width,
        sign_col_width,
    ) = match window.geometry() {
        Some(geom) => (
            true,
            MingaRect::from(&geom.total_rect),
            MingaRect::from(&geom.content_rect),
            MingaRect::from(&geom.text_rect),
            MingaRect::from(&geom.gutter_rect),
            MingaRect::from(&geom.clip_rect),
            geom.viewport_rows,
            geom.viewport_cols,
            geom.viewport_top,
            geom.viewport_left,
            geom.viewport_total_lines,
            geom.viewport_visual_row_offset,
            geom.viewport_total_visual_rows,
            geom.line_number_width,
            geom.sign_col_width,
        ),
        None => (
            false,
            MingaRect::default(),
            MingaRect::default(),
            MingaRect::default(),
            MingaRect::default(),
            MingaRect::default(),
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
        ),
    };
    let (has_anchor, anchor_row, anchor_line) = match window.anchor() {
        Some(anchor) => (true, anchor.row, anchor.line),
        None => (false, 0, 0),
    };

    MingaWindowMeta {
        window_id: window.window_id(),
        content_epoch: window.content_epoch(),
        store_mode,
        active: active_id == Some(window.window_id()),
        has_geometry,
        total_rect,
        content_rect,
        text_rect,
        gutter_rect,
        clip_rect,
        viewport_rows,
        viewport_cols,
        viewport_top,
        viewport_left,
        viewport_total_lines,
        viewport_visual_row_offset,
        viewport_total_visual_rows,
        line_number_width,
        sign_col_width,
        cursor_visible: cursor.visible,
        cursor_row: cursor.row,
        cursor_col: cursor.col,
        cursor_shape: cursor.shape,
        scroll_left: window.scroll_left(),
        row_count: window.store().len(),
        has_anchor,
        anchor_row,
        anchor_line,
    }
}

/// Creates a new `MingaCoreHandle`.
#[unsafe(no_mangle)]
pub extern "C" fn minga_core_new() -> *mut MingaCoreHandle {
    catch_unwind(|| Box::into_raw(Box::new(MingaCoreHandle(MingaCore::new()))))
        .unwrap_or(ptr::null_mut())
}

/// Frees a `MingaCoreHandle`. Safe with NULL.
///
/// # Safety
/// If `handle` is non-null, it must have been created by `minga_core_new` and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_free(handle: *mut MingaCoreHandle) {
    if handle.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` was allocated via `Box::into_raw` in `minga_core_new` and is non-null.
        drop(unsafe { Box::from_raw(handle) });
    }));
}

/// Resets admission identity after `reset_probe`, preserving committed content, chrome, and any active quit handshake until replacement publishes.
///
/// # Safety
/// If `handle` is non-null, it must have been created by `minga_core_new` and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_reset_connection(handle: *mut MingaCoreHandle) {
    if handle.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and exclusively owned by this FFI call.
        unsafe { &mut *handle }.0.reset_connection();
    }));
}

/// Returns the wire protocol version compiled into `minga-wire`.
#[unsafe(no_mangle)]
pub extern "C" fn minga_core_protocol_version() -> u16 {
    opcodes::PROTOCOL_VERSION
}

/// Returns the default macOS GUI capabilities (format 2).
#[unsafe(no_mangle)]
pub extern "C" fn minga_core_default_macos_capabilities() -> MingaCapabilities {
    let caps = default_macos_capabilities();
    MingaCapabilities {
        frontend_type: caps.frontend_type,
        color_depth: caps.color_depth,
        unicode_width: caps.unicode_width,
        image_support: caps.image_support,
        float_support: caps.float_support,
        text_rendering: caps.text_rendering,
        semantic_ui: caps.semantic_ui,
        resource_policy_version: caps.resource_policy_version,
        max_frame_bytes: caps.max_frame_bytes,
        max_frame_commands: caps.max_frame_commands,
        max_window_rows: caps.max_window_rows,
        has_v3: false,
        platform: 0,
        presentation_boundary: 0,
        focus_evidence: 0,
    }
}

/// Feeds `{:packet, 4}` bytes into the core session.
///
/// # Safety
/// `handle` must be a valid handle from `minga_core_new`, `ptr` must be valid for `len` bytes when `len > 0`, and `out_status` (if non-null) must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_feed_bytes(
    handle: *mut MingaCoreHandle,
    ptr: *const u8,
    len: usize,
    out_status: *mut MingaFeedStatus,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            if !out_status.is_null() {
                // SAFETY: `out_status` was checked non-null.
                unsafe { *out_status = MingaFeedStatus::default() };
            }
            return false;
        }
        // SAFETY: `handle` is non-null and exclusively owned by this FFI call.
        let core = &mut unsafe { &mut *handle }.0;
        // SAFETY: `bytes_from_raw` checks `len == 0` / null and borrows only for this call.
        let Some(bytes) = (unsafe { bytes_from_raw(ptr, len) }) else {
            if !out_status.is_null() {
                // SAFETY: `out_status` was checked non-null.
                unsafe {
                    *out_status = MingaFeedStatus {
                        ok: false,
                        revision: core.revision(),
                        ..MingaFeedStatus::default()
                    };
                }
            }
            return false;
        };
        let summary = core.feed_bytes(bytes);
        if !out_status.is_null() {
            // SAFETY: `out_status` was checked non-null and points to valid `MingaFeedStatus`.
            unsafe {
                *out_status = MingaFeedStatus {
                    ok: summary.ok,
                    revision: summary.revision,
                    frames_committed: summary.frames_committed,
                    frames_rejected: summary.frames_rejected,
                    last_applied_generation: summary.last_applied_generation,
                    last_applied_frame_seq: summary.last_applied_frame_seq,
                    shutdown_requested: summary.shutdown_requested,
                    protocol_error: summary.protocol_error,
                };
            }
        }
        summary.ok
    }))
    .unwrap_or(false)
}

/// Opaque reader-thread framer for one connection: splits the BEAM's `{:packet, 4}` stream and decodes each packet into deliveries.
pub struct MingaInboundFramer(PacketAssembler);

/// Opaque deliveries decoded from one packet, owned by whoever holds the pointer until `minga_core_receive` takes them.
pub struct MingaDeliveries(Vec<Delivery>);

/// One frame the core settled; see [`crate::state::Settlement`].
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSettlement {
    /// 0 dropped (no status sent), 1 `frame_applied`, 2 `frame_rejected`, 3 `window_ref_miss`.
    pub status: u8,
    pub generation: u32,
    pub frame_seq: u32,
    pub base_frame_seq: u32,
    pub last_applied_frame_seq: u32,
    pub reason: u8,
    pub disposition: u8,
    pub window_id: u16,
    /// The `input_seq` the frame's `commit_frame` echoed; 0 for a failed transaction.
    pub input_seq: u32,
    /// The `presentation_target` the settled frame sent, whether or not it committed; false for a failed transaction.
    pub has_presentation_target: bool,
    pub presentation_target_token: u64,
    pub presentation_target_window_id: u16,
    pub presentation_target_revision: u32,
    pub presentation_target_focus_required: bool,
}

impl From<Settlement> for MingaSettlement {
    fn from(settlement: Settlement) -> Self {
        let (status, reason, disposition, window_id) = match settlement.status {
            SettledStatus::Dropped => (0, 0, 0, 0),
            SettledStatus::Applied => (1, 0, 0, 0),
            SettledStatus::Rejected {
                reason,
                disposition,
            } => (2, reason, disposition, 0),
            SettledStatus::RefMiss { window_id } => (3, 0, 0, window_id),
        };
        let target = settlement.presentation_target;
        Self {
            status,
            generation: settlement.generation,
            frame_seq: settlement.frame_seq,
            base_frame_seq: settlement.base_frame_seq,
            last_applied_frame_seq: settlement.last_applied_frame_seq,
            reason,
            disposition,
            window_id,
            input_seq: settlement.input_seq,
            has_presentation_target: target.is_some(),
            presentation_target_token: target.map_or(0, |t| t.token),
            presentation_target_window_id: target.map_or(0, |t| t.window_id),
            presentation_target_revision: target.map_or(0, |t| t.revision),
            presentation_target_focus_required: target.is_some_and(|t| t.focus_required),
        }
    }
}

/// Creates a framer that refuses packets longer than `max_packet_bytes` (capped at the wire maximum).
#[unsafe(no_mangle)]
pub extern "C" fn minga_framer_new(max_packet_bytes: usize) -> *mut MingaInboundFramer {
    catch_unwind(|| {
        Box::into_raw(Box::new(MingaInboundFramer(PacketAssembler::new(
            max_packet_bytes,
        ))))
    })
    .unwrap_or(ptr::null_mut())
}

/// The ceilings an open transaction may grow to while a framer retains it ([`TransactionLimits`]).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTransactionLimits {
    pub commands: u64,
    pub staged_bytes: u64,
    pub wire_bytes: u64,
    pub rows: u64,
    pub spans: u64,
    pub overlays: u64,
    pub splice_entries: u64,
    pub locator_entries: u64,
}

impl From<TransactionLimits> for MingaTransactionLimits {
    fn from(limits: TransactionLimits) -> Self {
        let s = limits.structural;
        Self {
            commands: limits.commands as u64,
            staged_bytes: limits.staged_bytes as u64,
            wire_bytes: limits.wire_bytes as u64,
            rows: s.rows as u64,
            spans: s.spans as u64,
            overlays: s.overlays as u64,
            splice_entries: s.splice_entries as u64,
            locator_entries: s.locator_entries as u64,
        }
    }
}

impl From<MingaTransactionLimits> for TransactionLimits {
    fn from(limits: MingaTransactionLimits) -> Self {
        let size = |v: u64| usize::try_from(v).unwrap_or(usize::MAX);
        Self {
            commands: size(limits.commands),
            staged_bytes: size(limits.staged_bytes),
            wire_bytes: size(limits.wire_bytes),
            structural: StructuralWeight {
                rows: size(limits.rows),
                spans: size(limits.spans),
                overlays: size(limits.overlays),
                splice_entries: size(limits.splice_entries),
                locator_entries: size(limits.locator_entries),
            },
        }
    }
}

/// Writes the production transaction limits to `out`. Safe with NULL.
///
/// # Safety
/// If non-null, `out` must be valid for one write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transaction_limits_default(out: *mut MingaTransactionLimits) {
    if !out.is_null() {
        // SAFETY: the caller guarantees `out` is valid for one write.
        unsafe { out.write(TransactionLimits::DEFAULT.into()) };
    }
}

/// Creates a framer like `minga_framer_new` whose open transactions may grow only to `*limits`. Tests use it to reach the limits with small frames; NULL `limits` means the production ones.
///
/// # Safety
/// If non-null, `limits` must be valid for one read.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_framer_new_with_limits(
    max_packet_bytes: usize,
    limits: *const MingaTransactionLimits,
) -> *mut MingaInboundFramer {
    let limits = if limits.is_null() {
        TransactionLimits::DEFAULT
    } else {
        // SAFETY: the caller guarantees a non-null `limits` is valid for one read.
        unsafe { limits.read() }.into()
    };
    catch_unwind(|| {
        Box::into_raw(Box::new(MingaInboundFramer(PacketAssembler::with_limits(
            max_packet_bytes,
            limits,
        ))))
    })
    .unwrap_or(ptr::null_mut())
}

/// Writes the identity of the transaction `framer` holds open, waiting for its `commit_frame`, and returns true; returns false, writing nothing, between frames or for NULL arguments.
///
/// # Safety
/// `framer` must be valid or NULL; non-null `out_generation` and `out_frame_seq` must be valid for one write.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_framer_open_transaction(
    framer: *const MingaInboundFramer,
    out_generation: *mut u32,
    out_frame_seq: *mut u32,
) -> bool {
    if framer.is_null() || out_generation.is_null() || out_frame_seq.is_null() {
        return false;
    }
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `framer` is non-null and valid by the caller's guarantee.
        let Some((generation, frame_seq)) = unsafe { &*framer }.0.open_transaction() else {
            return false;
        };
        // SAFETY: both outputs are non-null and valid for one write.
        unsafe {
            out_generation.write(generation);
            out_frame_seq.write(frame_seq);
        }
        true
    }))
    .unwrap_or(false)
}

/// Frees a framer. Safe with NULL.
///
/// # Safety
/// If non-null, `framer` must come from `minga_framer_new` and not have been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_framer_free(framer: *mut MingaInboundFramer) {
    if framer.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `framer` came from `Box::into_raw` in `minga_framer_new` and is non-null.
        drop(unsafe { Box::from_raw(framer) });
    }));
}

/// Appends bytes read from the BEAM. A payload pointer from `minga_framer_next_packet` stops being valid.
///
/// # Safety
/// `framer` must be valid; `ptr` must be valid for `len` bytes when `len > 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_framer_push(
    framer: *mut MingaInboundFramer,
    ptr: *const u8,
    len: usize,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if framer.is_null() {
            return false;
        }
        // SAFETY: `bytes_from_raw` checks `len == 0` / null and borrows only for this call.
        let Some(bytes) = (unsafe { bytes_from_raw(ptr, len) }) else {
            return false;
        };
        // SAFETY: `framer` is non-null and exclusively owned by this call.
        unsafe { &mut *framer }.0.push(bytes);
        true
    }))
    .unwrap_or(false)
}

/// Takes the next complete packet. Returns 0 when more bytes are needed, 1 for a packet, and 2 when a length prefix is over the limit (written to `out_declared_len`); after 2 the connection must end.
///
/// For a packet, `out_payload`/`out_payload_len` borrow its payload from the framer until the next `minga_framer_push` or `minga_framer_free`, and `out_deliveries` receives an owned handle for `minga_core_receive` or `minga_deliveries_free`.
///
/// # Safety
/// Every pointer must be valid and writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_framer_next_packet(
    framer: *mut MingaInboundFramer,
    out_payload: *mut *const u8,
    out_payload_len: *mut usize,
    out_deliveries: *mut *mut MingaDeliveries,
    out_declared_len: *mut u32,
) -> u8 {
    catch_unwind(AssertUnwindSafe(|| {
        if framer.is_null()
            || out_payload.is_null()
            || out_payload_len.is_null()
            || out_deliveries.is_null()
            || out_declared_len.is_null()
        {
            return 0;
        }
        // SAFETY: `framer` is non-null and exclusively owned by this call.
        let assembler = &mut unsafe { &mut *framer }.0;
        match assembler.next_packet() {
            Ok(None) => 0,
            Ok(Some(packet)) => {
                let payload = assembler.payload(packet.payload);
                // SAFETY: every out pointer was checked non-null.
                unsafe {
                    *out_payload = payload.as_ptr();
                    *out_payload_len = payload.len();
                    *out_deliveries = Box::into_raw(Box::new(MingaDeliveries(packet.deliveries)));
                }
                1
            }
            Err(StreamError::PacketTooLarge(declared)) => {
                // SAFETY: `out_declared_len` was checked non-null.
                unsafe { *out_declared_len = declared };
                2
            }
        }
    }))
    .unwrap_or(0)
}

/// Frees deliveries that were never received. Safe with NULL.
///
/// # Safety
/// If non-null, `deliveries` must come from `minga_framer_next_packet` and not have been freed or received.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_deliveries_free(deliveries: *mut MingaDeliveries) {
    if deliveries.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `deliveries` came from `Box::into_raw` and is non-null.
        drop(unsafe { Box::from_raw(deliveries) });
    }));
}

/// Takes ownership of one packet's deliveries; they wait for `minga_core_settle_step`. Frees `deliveries` even when `handle` is NULL.
///
/// # Safety
/// `handle` must be valid or NULL; `deliveries`, if non-null, must come from `minga_framer_next_packet` and not have been freed or received.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_receive(
    handle: *mut MingaCoreHandle,
    deliveries: *mut MingaDeliveries,
) {
    if deliveries.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `deliveries` came from `Box::into_raw` and ownership moves here.
        let owned = unsafe { Box::from_raw(deliveries) };
        if handle.is_null() {
            return;
        }
        // SAFETY: `handle` is non-null and exclusively owned by this call.
        unsafe { &mut *handle }.0.receive(owned.0);
    }));
}

/// Settles the next waiting delivery. The core alone decides each frame; Swift passes no verdict.
///
/// Returns 0 when nothing is waiting, 1 when out-of-band commands queued their effects, 2 when a frame was settled into `out`, and 255 for invalid arguments.
///
/// # Safety
/// `handle` and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_settle_step(
    handle: *mut MingaCoreHandle,
    out: *mut MingaSettlement,
) -> u8 {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out.is_null() {
            return 255;
        }
        // SAFETY: `handle` is non-null and exclusively owned by this call.
        match unsafe { &mut *handle }.0.settle_step() {
            SettleStep::Exhausted => 0,
            SettleStep::OutOfBand => 1,
            SettleStep::Settled(settlement) => {
                // SAFETY: `out` was checked non-null.
                unsafe { *out = settlement.into() };
                2
            }
        }
    }))
    .unwrap_or(255)
}

/// A new connection replaced the old one: drops its committed frames, chrome, waiting deliveries, statuses and effects. The quit handshake is untouched.
///
/// # Safety
/// If non-null, `handle` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_replace_connection(handle: *mut MingaCoreHandle) {
    if handle.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `handle` is non-null and exclusively owned by this call.
        unsafe { &mut *handle }.0.replace_connection();
    }));
}

/// Returns the monotonic committed revision.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_revision(handle: *const MingaCoreHandle) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        unsafe { &*handle }.0.revision()
    }))
    .unwrap_or(0)
}

/// Returns the committed frame identity.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_frame_identity(
    handle: *const MingaCoreHandle,
) -> MingaFrameIdentity {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return MingaFrameIdentity::default();
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        match core.committed().identity() {
            Some(id) => MingaFrameIdentity {
                has_identity: true,
                generation: id.generation,
                frame_seq: id.frame_seq,
            },
            None => MingaFrameIdentity::default(),
        }
    }))
    .unwrap_or_default()
}

/// Returns the theme color summary.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_theme_summary(
    handle: *const MingaCoreHandle,
) -> MingaThemeSummary {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return MingaThemeSummary::default();
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let theme = core.committed().theme();
        let window_bg = core.sidecar().window_bg;
        MingaThemeSummary {
            has_theme: !theme.colors().is_empty(),
            editor_bg: theme.color(0x01).unwrap_or(0),
            editor_fg: theme.color(0x02).unwrap_or(0),
            accent: theme.color(0x40).unwrap_or(0),
            selection_bg: theme.color(0x5B).unwrap_or(0),
            gutter_fg: theme.color(0x50).unwrap_or(0),
            gutter_current_fg: theme.color(0x51).unwrap_or(0),
            has_window_bg: window_bg.is_some(),
            window_bg: window_bg.unwrap_or(0),
        }
    }))
    .unwrap_or_default()
}

/// Looks up one committed theme color slot (`0xRRGGBB`).
///
/// # Safety
/// `handle` (if non-null) must be a valid handle from `minga_core_new`, and `out_rgb` (if non-null) must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_theme_rgb(
    handle: *const MingaCoreHandle,
    slot_id: u8,
    out_rgb: *mut u32,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_rgb.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let Some(rgb) = core.committed().theme().color(slot_id) else {
            return false;
        };
        // SAFETY: `out_rgb` was checked non-null.
        unsafe { *out_rgb = rgb };
        true
    }))
    .unwrap_or(false)
}

/// Returns the active primary font configuration.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_font(handle: *const MingaCoreHandle) -> MingaFontConfig {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return MingaFontConfig::default();
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let sidecar = core.sidecar();
        let line_spacing_x100 = core.chrome().line_spacing_x100();
        match &sidecar.font {
            Some(font) => {
                let bytes = font.family.as_bytes();
                MingaFontConfig {
                    has_font: true,
                    family_ptr: if bytes.is_empty() {
                        ptr::null()
                    } else {
                        bytes.as_ptr()
                    },
                    family_len: bytes.len(),
                    size: font.size,
                    weight: font.weight,
                    ligatures: font.ligatures,
                    line_spacing_x100,
                }
            }
            None => MingaFontConfig {
                line_spacing_x100,
                ..MingaFontConfig::default()
            },
        }
    }))
    .unwrap_or_default()
}

/// Looks up a registered secondary font family by `font_id`.
///
/// # Safety
/// `handle`, `out_ptr`, and `out_len` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_registered_font(
    handle: *const MingaCoreHandle,
    font_id: u8,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_ptr.is_null() || out_len.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let Some(font) = core.committed().fonts().get(&font_id) else {
            return false;
        };
        let bytes = font.family.as_bytes();
        // SAFETY: `out_ptr` and `out_len` were checked non-null.
        unsafe {
            *out_ptr = if bytes.is_empty() {
                ptr::null()
            } else {
                bytes.as_ptr()
            };
            *out_len = bytes.len();
        }
        true
    }))
    .unwrap_or(false)
}

/// Returns the number of committed windows.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_window_count(handle: *const MingaCoreHandle) -> usize {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        unsafe { &*handle }.0.committed().windows().len()
    }))
    .unwrap_or(0)
}

/// Populates `out_meta` for the window at `window_index` (ascending window_id order).
///
/// # Safety
/// `handle` and `out_meta` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_window_meta(
    handle: *const MingaCoreHandle,
    window_index: usize,
    out_meta: *mut MingaWindowMeta,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_meta.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let Some(window) = core.committed().windows().values().nth(window_index) else {
            return false;
        };
        let meta = build_window_meta(window, core.active_window_id());
        // SAFETY: `out_meta` was checked non-null.
        unsafe { *out_meta = meta };
        true
    }))
    .unwrap_or(false)
}

/// Populates `out_meta` for the window with `window_id`.
///
/// # Safety
/// `handle` and `out_meta` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_window_meta_by_id(
    handle: *const MingaCoreHandle,
    window_id: u16,
    out_meta: *mut MingaWindowMeta,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_meta.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let Some(window) = core.committed().window(window_id) else {
            return false;
        };
        let meta = build_window_meta(window, core.active_window_id());
        // SAFETY: `out_meta` was checked non-null.
        unsafe { *out_meta = meta };
        true
    }))
    .unwrap_or(false)
}

/// Returns the number of rows in `window_id`'s store (0 if window not found).
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_window_row_count(
    handle: *const MingaCoreHandle,
    window_id: u16,
) -> usize {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        core.committed()
            .window(window_id)
            .map_or(0, |w| w.store().len())
    }))
    .unwrap_or(0)
}

/// Populates `out_row` with metadata and a zero-copy borrowed pointer to the row's UTF-8 bytes.
///
/// # Safety
/// `handle` and `out_row` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_window_row(
    handle: *const MingaCoreHandle,
    window_id: u16,
    row_index: usize,
    out_row: *mut MingaWindowRowView,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_row.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let Some(window) = core.committed().window(window_id) else {
            return false;
        };
        let Some(row) = window.store().row(row_index) else {
            return false;
        };
        let text = row.text();
        let text_len = text.len();
        let text_ptr = if text_len == 0 {
            ptr::null()
        } else {
            text.as_ptr()
        };
        // SAFETY: `out_row` was checked non-null. `text_ptr` borrows directly from
        // `Arc<RowContent>` inside `Model::committed`, valid until next `feed_bytes` or `free`.
        unsafe {
            *out_row = MingaWindowRowView {
                text_ptr,
                text_len,
                row_type: row.row_type(),
                row_id: row.row_id(),
                buf_line: row.sent_buf_line(),
                content_hash: row.content_hash(),
                source_lines: row.source_lines(),
                span_count: row.spans().len(),
                inline_object_count: row.inline_objects().len(),
            };
        }
        true
    }))
    .unwrap_or(false)
}

/// Populates `out_span` for `span_index` on `row_index` of `window_id`.
///
/// # Safety
/// `handle` and `out_span` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_window_row_span(
    handle: *const MingaCoreHandle,
    window_id: u16,
    row_index: usize,
    span_index: usize,
    out_span: *mut MingaRowSpan,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_span.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let Some(window) = core.committed().window(window_id) else {
            return false;
        };
        let Some(row) = window.store().row(row_index) else {
            return false;
        };
        let Some(span) = row.spans().get(span_index) else {
            return false;
        };
        // SAFETY: `out_span` was checked non-null.
        unsafe {
            *out_span = MingaRowSpan {
                start_col: span.start_col,
                end_col: span.end_col,
                fg: span.fg,
                bg: span.bg,
                attrs: span.attrs,
                font_weight: span.font_weight,
                font_id: span.font_id,
            };
        }
        true
    }))
    .unwrap_or(false)
}

/// Returns committed chrome summary metadata.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_chrome_summary(
    handle: *const MingaCoreHandle,
) -> MingaChromeSummary {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return MingaChromeSummary::default();
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let chrome = core.chrome();
        let (has_focus_owner, focus_surface, focus_responder, focus_window_id, focus_generation) =
            match chrome.focus() {
                Some(f) => (true, f.surface, f.responder, f.window_id, f.generation),
                None => (false, 0, 0, 0, 0),
            };
        let (
            commit_owner_kind,
            has_commit_owner_window_id,
            commit_owner_window_id,
            has_commit_owner_presentation_id,
            commit_owner_presentation_id,
            commit_owner_aux_id,
        ) = match chrome.commit_owner() {
            CommitOwner::Unknown => (0, false, 0, false, 0, 0),
            CommitOwner::Document {
                window_id,
                presentation_id,
            } => (
                1,
                window_id.is_some(),
                window_id.unwrap_or(0),
                presentation_id.is_some(),
                presentation_id.unwrap_or(0),
                0,
            ),
            CommitOwner::ActMenuBound { offer_id } => (2, false, 0, false, 0, offer_id),
            CommitOwner::SubagentPeek {
                window_id,
                token_hash,
            } => (3, true, window_id, false, 0, token_hash),
            CommitOwner::Other => (4, false, 0, false, 0, 0),
        };
        MingaChromeSummary {
            has_focus_owner,
            focus_surface,
            focus_responder,
            focus_window_id,
            focus_generation,
            commit_owner_kind,
            has_commit_owner_window_id,
            commit_owner_window_id,
            has_commit_owner_presentation_id,
            commit_owner_presentation_id,
            commit_owner_aux_id,
            has_cursor_animation: chrome.cursor_animation().is_some(),
            cursor_animation_enabled: chrome.cursor_animation().unwrap_or(true),
            line_spacing_x100: chrome.line_spacing_x100(),
            last_input_seq: chrome.last_input_seq(),
            needs_you_count: chrome.needs_you_count(),
            open_surfaces_mask: chrome.open_surfaces_mask(),
        }
    }))
    .unwrap_or_default()
}

/// Populates per-window chrome metadata for `window_id`.
///
/// # Safety
/// `handle` and `out_meta` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_window_chrome(
    handle: *const MingaCoreHandle,
    window_id: u16,
    out_meta: *mut MingaWindowChromeMeta,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_meta.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        let Some(win) = core.chrome().window(window_id) else {
            return false;
        };
        let meta = match win.gutter.as_deref() {
            Some(g) => MingaWindowChromeMeta {
                has_gutter: true,
                gutter_active: g.window.is_active != 0,
                line_number_width: g.layout.line_number_width,
                sign_col_width: g.layout.sign_col_width,
                line_number_style: g.number_style.to_wire(),
                has_cursor_line: g.cursor_line.is_some(),
                cursor_line: g.cursor_line.unwrap_or(0),
                gutter_entry_count: g.entries.len(),
                has_authorship: g.authorship.is_some(),
                has_indent_guides: win.guides.is_some(),
                has_presentation_id: win.presentation_id.is_some(),
                presentation_id: win.presentation_id.unwrap_or(0),
                accessibility_generation: win.accessibility_generation,
            },
            None => MingaWindowChromeMeta {
                has_gutter: false,
                gutter_active: false,
                line_number_width: 0,
                sign_col_width: 0,
                line_number_style: 0,
                has_cursor_line: false,
                cursor_line: 0,
                gutter_entry_count: 0,
                has_authorship: false,
                has_indent_guides: win.guides.is_some(),
                has_presentation_id: win.presentation_id.is_some(),
                presentation_id: win.presentation_id.unwrap_or(0),
                accessibility_generation: win.accessibility_generation,
            },
        };
        // SAFETY: `out_meta` was checked non-null.
        unsafe { *out_meta = meta };
        true
    }))
    .unwrap_or(false)
}

/// The chrome one published frame left, shared with the session that published it (`MingaCore::chrome_snapshot`). It never changes: later frames replace the session's chrome, not this one. Every pointer an accessor returns borrows from it and stays valid until `minga_chrome_snapshot_free`.
pub struct MingaChromeSnapshot(pub(crate) Arc<Chrome>);

/// The committed `gui_focus_owner` (0xAA).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MingaFocusOwner {
    pub responder: u8,
    pub surface: u8,
    pub window_id: u32,
    pub generation: u32,
}

/// The committed `gui_search_state`. `query_ptr` borrows the query's bytes from the snapshot.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaSearchState {
    pub active: bool,
    pub match_count: u32,
    pub current_index: u32,
    pub flags: u8,
    pub query_ptr: *const u8,
    pub query_len: usize,
    pub session_id: u32,
    pub acknowledged_edit_seq: u32,
    pub status: u8,
}

impl Default for MingaSearchState {
    fn default() -> Self {
        Self {
            active: false,
            match_count: 0,
            current_index: 0,
            flags: 0,
            query_ptr: ptr::null(),
            query_len: 0,
            session_id: 0,
            acknowledged_edit_seq: 0,
            status: 0,
        }
    }
}

/// Borrows the chrome behind a snapshot pointer, or `None` for NULL.
///
/// # Safety
/// `snapshot`, when non-null, must come from `minga_core_chrome_snapshot` and not yet be freed.
unsafe fn snapshot_chrome<'a>(snapshot: *const MingaChromeSnapshot) -> Option<&'a Chrome> {
    // SAFETY: the caller guarantees a live snapshot or NULL.
    unsafe { snapshot.as_ref() }.map(|s| s.0.as_ref())
}

/// Returns the chrome the session's last published frame left, as a new snapshot the caller owns and frees with `minga_chrome_snapshot_free`. NULL when `handle` is NULL.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_chrome_snapshot(
    handle: *const MingaCoreHandle,
) -> *mut MingaChromeSnapshot {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        Box::into_raw(Box::new(MingaChromeSnapshot(core.chrome_snapshot())))
    }))
    .unwrap_or(ptr::null_mut())
}

/// Frees a snapshot. Safe with NULL.
///
/// # Safety
/// If `snapshot` is non-null, it must come from `minga_core_chrome_snapshot` and not yet be freed. No pointer borrowed from it may be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_free(snapshot: *mut MingaChromeSnapshot) {
    if snapshot.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: allocated by `Box::into_raw` in `minga_core_chrome_snapshot` and non-null.
        drop(unsafe { Box::from_raw(snapshot) });
    }));
}

/// Writes the snapshot's focus owner. Returns false when no frame since the last keyframe named one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_focus_owner(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaFocusOwner,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live snapshot or NULL.
        let Some(owner) = unsafe { snapshot_chrome(snapshot) }.and_then(Chrome::focus) else {
            return false;
        };
        if out.is_null() {
            return false;
        }
        // SAFETY: `out` was checked non-null.
        unsafe {
            *out = MingaFocusOwner {
                responder: owner.responder,
                surface: owner.surface,
                window_id: owner.window_id,
                generation: owner.generation,
            };
        }
        true
    }))
    .unwrap_or(false)
}

/// Whether `snapshot` holds the very focus owner command `previous` holds, so no frame between them named the owner again. A NULL `previous` stands for the empty chrome before any frame.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_focus_owner(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees live snapshots or NULL.
        let (Some(current), previous) = (unsafe { snapshot_chrome(snapshot) }, unsafe {
            snapshot_chrome(previous)
        }) else {
            return false;
        };
        current.same_focus_command(previous.unwrap_or(&Chrome::default()))
    }))
    .unwrap_or(false)
}

/// Writes the snapshot's search state, borrowing its query bytes from the snapshot. Returns false when no frame since the last keyframe sent one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_search_state(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaSearchState,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live snapshot or NULL.
        let Some(search) = unsafe { snapshot_chrome(snapshot) }.and_then(Chrome::search_state)
        else {
            return false;
        };
        if out.is_null() {
            return false;
        }
        // SAFETY: `out` was checked non-null.
        unsafe {
            *out = MingaSearchState {
                active: search.active != 0,
                match_count: search.match_count,
                current_index: search.current_index,
                flags: search.flags,
                query_ptr: search.query.as_ptr(),
                query_len: search.query.len(),
                session_id: search.session_id,
                acknowledged_edit_seq: search.acknowledged_edit_seq,
                status: search.status,
            };
        }
        true
    }))
    .unwrap_or(false)
}

/// Whether `snapshot` holds the very search state command `previous` holds, so no frame between them sent it again. A NULL `previous` stands for the empty chrome before any frame.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_search_state(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees live snapshots or NULL.
        let (Some(current), previous) = (unsafe { snapshot_chrome(snapshot) }, unsafe {
            snapshot_chrome(previous)
        }) else {
            return false;
        };
        current.same_search_state_command(previous.unwrap_or(&Chrome::default()))
    }))
    .unwrap_or(false)
}

/// Borrows `window_id`'s committed authorship from the snapshot, or returns NULL when its gutter carries none. The pointer is valid until the snapshot is freed.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_authorship(
    snapshot: *const MingaChromeSnapshot,
    window_id: u16,
) -> *const Authorship {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees a live snapshot or NULL.
        unsafe { snapshot_chrome(snapshot) }
            .and_then(|chrome| chrome.window(window_id))
            .and_then(|window| window.gutter.as_deref())
            .and_then(|gutter| gutter.authorship.as_deref())
            .map_or(ptr::null(), ptr::from_ref)
    }))
    .unwrap_or(ptr::null())
}

/// The authorship's revision, which a later retain or patch names. 0 for NULL.
///
/// # Safety
/// `authorship` must be NULL or borrowed from a live snapshot.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_authorship_revision(authorship: *const Authorship) -> u64 {
    // SAFETY: the caller guarantees NULL or a live borrow.
    unsafe { authorship.as_ref() }.map_or(0, |a| a.revision)
}

/// Whether the authorship has no regions. True for NULL.
///
/// # Safety
/// `authorship` must be NULL or borrowed from a live snapshot.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_authorship_is_empty(authorship: *const Authorship) -> bool {
    // SAFETY: the caller guarantees NULL or a live borrow.
    unsafe { authorship.as_ref() }.is_none_or(Authorship::is_empty)
}

/// Resolves the strand on source line `buf_line`. `pin` is true for the first source row a pane shows, `continuation` for a wrapped row's later part. Returns false when no strand covers the line.
///
/// # Safety
/// `authorship` must be NULL or borrowed from a live snapshot; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_authorship_mark(
    authorship: *const Authorship,
    buf_line: u32,
    pin: bool,
    continuation: bool,
    out: *mut MingaAuthorshipStrand,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees NULL or a live borrow.
        let Some(authorship) = (unsafe { authorship.as_ref() }) else {
            return false;
        };
        let Some(mark) = authorship.mark(buf_line, pin, continuation) else {
            return false;
        };
        if out.is_null() {
            return false;
        }
        // SAFETY: `out` was checked non-null.
        unsafe {
            *out = MingaAuthorshipStrand {
                role: mark.region.role as u8,
                unit: mark.region.unit,
                first_line: mark.region.first_line,
                first_column: mark.region.first_column,
                last_line: mark.region.last_line,
                is_head: mark.head,
                shared_with_user: mark.shared,
            };
        }
        true
    }))
    .unwrap_or(false)
}

/// Borrows the label of authored unit `unit` (section 0x0D) into `out_ptr` and `out_len`. Returns false for unit 0 or a unit with no label.
///
/// # Safety
/// `authorship` must be NULL or borrowed from a live snapshot; `out_ptr` and `out_len` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_authorship_unit_label(
    authorship: *const Authorship,
    unit: u64,
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if unit == 0 || out_ptr.is_null() || out_len.is_null() {
            return false;
        }
        // SAFETY: the caller guarantees NULL or a live borrow.
        let Some(label) = (unsafe { authorship.as_ref() }).and_then(|a| a.unit_labels.get(&unit))
        else {
            return false;
        };
        // SAFETY: both outputs were checked non-null.
        unsafe {
            *out_ptr = label.as_ptr();
            *out_len = label.len();
        }
        true
    }))
    .unwrap_or(false)
}

/// Pops the next queued effect into `out_effect`.
///
/// # Safety
/// `handle` and `out_effect` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_take_effect(
    handle: *mut MingaCoreHandle,
    out_effect: *mut MingaCoreEffect,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_effect.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and exclusively owned by this FFI call.
        let core = &mut unsafe { &mut *handle }.0;
        let Some(effect) = core.take_effect() else {
            return false;
        };
        // SAFETY: `out_effect` was checked non-null.
        unsafe { *out_effect = ffi_effect(effect) };
        true
    }))
    .unwrap_or(false)
}

/// The C form of one effect; the caller frees its buffers with `minga_core_free_effect`.
fn ffi_effect(effect: Effect) -> MingaCoreEffect {
    match effect {
        Effect::Title(title) => MingaCoreEffect {
            kind: 0,
            text_buf: into_byte_buffer(title.into_bytes()),
            ..MingaCoreEffect::default()
        },
        Effect::WindowBackground(rgb) => MingaCoreEffect {
            kind: 1,
            u32_arg: rgb,
            ..MingaCoreEffect::default()
        },
        Effect::Clipboard { target, text } => MingaCoreEffect {
            kind: 2,
            u32_arg: u32::from(target.to_wire()),
            text_buf: into_byte_buffer(text.into_bytes()),
            ..MingaCoreEffect::default()
        },
        Effect::Font(font) => MingaCoreEffect {
            kind: 3,
            u32_arg: u32::from(font.size),
            u32_aux: u32::from(font.weight.to_wire()) | if font.ligatures { 0x100 } else { 0 },
            text_buf: into_byte_buffer(checked_text(&font.name).into_owned().into_bytes()),
            ..MingaCoreEffect::default()
        },
        Effect::FontFallback(families) => MingaCoreEffect {
            kind: 4,
            text_buf: into_byte_buffer(families.join("\n").into_bytes()),
            ..MingaCoreEffect::default()
        },
        Effect::ProtocolError(msg) => MingaCoreEffect {
            kind: 5,
            text_buf: into_byte_buffer(msg.into_bytes()),
            ..MingaCoreEffect::default()
        },
        Effect::QuitResponse(resp) => MingaCoreEffect {
            kind: 6,
            u32_arg: resp.request_id,
            u32_aux: u32::from(resp.outcome.to_wire()) | (u32::from(resp.dirty_count) << 8),
            text_buf: into_byte_buffer(checked_text(&resp.buffer_name).into_owned().into_bytes()),
            detail_buf: into_byte_buffer(checked_text(&resp.detail).into_owned().into_bytes()),
            ..MingaCoreEffect::default()
        },
        Effect::AgentDesktopNotification(notification) => MingaCoreEffect {
            kind: 7,
            u32_aux: u32::from(notification.kind.to_wire()),
            text_buf: into_byte_buffer(notification.identity.to_vec()),
            ..MingaCoreEffect::default()
        },
        Effect::Shutdown => MingaCoreEffect {
            kind: 8,
            ..MingaCoreEffect::default()
        },
        Effect::NeedsYouCount(count) => MingaCoreEffect {
            kind: 9,
            u32_arg: u32::from(count),
            ..MingaCoreEffect::default()
        },
        Effect::ResetProbe { epoch } => MingaCoreEffect {
            kind: 10,
            u32_arg: epoch,
            ..MingaCoreEffect::default()
        },
        // The bytes as the BEAM sent them: the extension reads its own payload.
        Effect::ExtensionRuntime(message) => MingaCoreEffect {
            kind: 11,
            text_buf: into_byte_buffer(message.extension_id),
            detail_buf: into_byte_buffer(message.channel),
            payload_buf: into_byte_buffer(message.payload),
            ..MingaCoreEffect::default()
        },
        Effect::LinkCursor(active) => MingaCoreEffect {
            kind: 12,
            u32_arg: u32::from(active),
            ..MingaCoreEffect::default()
        },
        // The family the committed model registers: empty means the primary font.
        Effect::RegisterFont(font) => MingaCoreEffect {
            kind: 13,
            u32_arg: u32::from(font.id),
            text_buf: into_byte_buffer(font.family.as_bytes().to_vec()),
            ..MingaCoreEffect::default()
        },
        Effect::PresentationOperation(operation) => MingaCoreEffect {
            kind: 14,
            u32_arg: operation.application_revision,
            u32_aux: u32::from(operation.window_id)
                | (u32::from(operation.postcondition.to_wire()) << 16),
            u64_arg: operation.operation_id,
            u64_aux: operation.target_token,
            ..MingaCoreEffect::default()
        },
        // The suggestion as display text, and whether it is exactly the path the BEAM sent.
        Effect::FileDialog(request) => {
            let (path, exact) = suggested_path(&request);
            MingaCoreEffect {
                kind: 15,
                u32_arg: request.request_id,
                u32_aux: u32::from(request.request_type.to_wire()) | if exact { 0x100 } else { 0 },
                text_buf: into_byte_buffer(path.into_owned().into_bytes()),
                ..MingaCoreEffect::default()
            }
        }
        // The path the shell may act on, or the path as display text with `u32_aux` 0 when it may not.
        Effect::FileLocation(action) => {
            let (path, openable) = match file_location_path(&action) {
                Some(path) => (path.to_owned(), true),
                None => (checked_text(&action.path).into_owned(), false),
            };
            MingaCoreEffect {
                kind: 16,
                u32_arg: u32::from(action.kind.to_wire()),
                u32_aux: u32::from(openable),
                text_buf: into_byte_buffer(path.into_bytes()),
                ..MingaCoreEffect::default()
            }
        }
        Effect::DropResult(result) => MingaCoreEffect {
            kind: 17,
            u32_arg: result.drop_id,
            u32_aux: u32::from(result.outcome.to_wire()),
            text_buf: into_byte_buffer(
                checked_text(&result.announcement).into_owned().into_bytes(),
            ),
            ..MingaCoreEffect::default()
        },
        Effect::AssetPut(chunk) => MingaCoreEffect {
            kind: 18,
            u32_arg: chunk.total_bytes,
            u32_aux: chunk.offset,
            text_buf: into_byte_buffer(chunk.sha256.clone()),
            detail_buf: into_byte_buffer(chunk.media_type.clone()),
            payload_buf: into_byte_buffer(chunk.data.clone()),
            ..MingaCoreEffect::default()
        },
        Effect::AssetRelease(release) => MingaCoreEffect {
            kind: 19,
            text_buf: into_byte_buffer(release.sha256.clone()),
            ..MingaCoreEffect::default()
        },
        Effect::InlineObjectAssets(assets) => {
            let mut out = Vec::new();
            let count = u16::try_from(assets.entries.len()).unwrap_or(u16::MAX);
            out.extend_from_slice(&count.to_be_bytes());
            for entry in assets.entries.iter().take(usize::from(count)) {
                out.extend_from_slice(&entry.object_id.to_be_bytes());
                out.extend_from_slice(&entry.byte_size.to_be_bytes());
                let sha_len = u16::try_from(entry.sha256.len()).unwrap_or(0);
                out.extend_from_slice(&sha_len.to_be_bytes());
                out.extend_from_slice(&entry.sha256[..usize::from(sha_len)]);
                let media_len = u16::try_from(entry.media_type.len()).unwrap_or(0);
                out.extend_from_slice(&media_len.to_be_bytes());
                out.extend_from_slice(&entry.media_type[..usize::from(media_len)]);
                let name_len = u16::try_from(entry.filename.len()).unwrap_or(0);
                out.extend_from_slice(&name_len.to_be_bytes());
                out.extend_from_slice(&entry.filename[..usize::from(name_len)]);
            }
            MingaCoreEffect {
                kind: 20,
                u32_arg: u32::from(assets.window_id),
                payload_buf: into_byte_buffer(out),
                ..MingaCoreEffect::default()
            }
        }
        Effect::InlineObjectPreview(preview) => MingaCoreEffect {
            kind: 21,
            u32_arg: u32::from(preview.window_id),
            u32_aux: preview.object_id,
            ..MingaCoreEffect::default()
        },
        Effect::MessageImages(images) => {
            let mut out = Vec::new();
            let entry_count = u16::try_from(images.entries.len()).unwrap_or(u16::MAX);
            out.extend_from_slice(&entry_count.to_be_bytes());
            for entry in images.entries.iter().take(usize::from(entry_count)) {
                out.extend_from_slice(&entry.message_id.to_be_bytes());
                let img_count = u16::try_from(entry.images.len()).unwrap_or(u16::MAX);
                out.extend_from_slice(&img_count.to_be_bytes());
                for img in entry.images.iter().take(usize::from(img_count)) {
                    out.extend_from_slice(&img.start_byte.to_be_bytes());
                    out.extend_from_slice(&img.end_byte.to_be_bytes());
                    out.extend_from_slice(&img.byte_size.to_be_bytes());
                    out.push(img.available);
                    for field in [&img.label, &img.filename, &img.media_type, &img.sha256] {
                        let len = u16::try_from(field.len()).unwrap_or(0);
                        out.extend_from_slice(&len.to_be_bytes());
                        out.extend_from_slice(&field[..usize::from(len)]);
                    }
                }
            }
            MingaCoreEffect {
                kind: 22,
                u32_arg: u32::from(images.surface),
                payload_buf: into_byte_buffer(out),
                ..MingaCoreEffect::default()
            }
        }
    }
}

/// Frees buffers owned by a `MingaCoreEffect`.
///
/// # Safety
/// Any non-null buffers inside `effect` must have come from `minga_core_take_effect` and not yet been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_free_effect(effect: MingaCoreEffect) {
    // SAFETY: Caller guarantees `text_buf`, `detail_buf` and `payload_buf` came from this library and are not double-freed.
    unsafe {
        minga_core_free_bytes(effect.text_buf);
        minga_core_free_bytes(effect.detail_buf);
        minga_core_free_bytes(effect.payload_buf);
    }
}

/// What the shell does after one quit transition; see [`crate::quit::QuitDirectives`].
///
/// `reply_to_host` is 0 for no reply, 1 to terminate, and 2 to cancel or release the waiting host. `disposition` is 0 when the transition settles no core exit, otherwise 1 + [`CoreExitDisposition`]. Free with `minga_core_free_quit_directives`.
#[repr(C)]
#[derive(Debug, Default)]
pub struct MingaQuitDirectives {
    pub has_request: bool,
    pub request_id: u32,
    pub reply_to_host: u8,
    pub quit_application: bool,
    pub restore_focus: bool,
    pub pending: bool,
    pub disposition: u8,
    pub failure: MingaByteBuffer,
}

impl From<QuitDirectives> for MingaQuitDirectives {
    fn from(d: QuitDirectives) -> MingaQuitDirectives {
        MingaQuitDirectives {
            has_request: d.send_request.is_some(),
            request_id: d.send_request.unwrap_or(0),
            reply_to_host: match d.reply_to_host {
                None => 0,
                Some(true) => 1,
                Some(false) => 2,
            },
            quit_application: d.quit_application,
            restore_focus: d.restore_focus,
            pending: d.pending,
            disposition: d.disposition.map_or(0, |disposition| disposition as u8 + 1),
            failure: d.failure.map_or_else(MingaByteBuffer::default, |text| {
                into_byte_buffer(text.into_bytes())
            }),
        }
    }
}

/// Reports one host lifecycle event to the quit handshake and writes what the shell does next.
///
/// Events: 0 Quit chosen (`flag` = waiting for the first frame), 1 startup finished, 2 request written (`flag` = delivered), 3 core exited, 4 connection replaced, 5 transport closed, 6 transport recovery expired, 7 startup failed. Returns false for an unknown event or null pointers.
///
/// # Safety
/// `handle` and `out` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_quit_event(
    handle: *mut MingaCoreHandle,
    event: u8,
    flag: bool,
    out: *mut MingaQuitDirectives,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and exclusively owned by this FFI call.
        let quit = unsafe { &mut *handle }.0.quit();
        let directives = match event {
            0 => quit.begin(flag),
            1 => quit.startup_did_finish(),
            2 => quit.request_sent(flag),
            3 => quit.core_did_exit(),
            4 => quit.replace_connection(),
            5 => quit.transport_did_disconnect(),
            6 => quit.transport_recovery_did_expire(),
            7 => quit.startup_did_fail(),
            _ => return false,
        };
        // SAFETY: `out` was checked non-null.
        unsafe { *out = directives.into() };
        true
    }))
    .unwrap_or(false)
}

/// Applies one `application_quit_response` effect. Returns false, writing nothing, when the response does not match the active request or a pointer is invalid.
///
/// # Safety
/// `handle` and `out` must be valid; `buffer_name` and `detail` must be valid for their lengths during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_quit_receive(
    handle: *mut MingaCoreHandle,
    request_id: u32,
    outcome: u8,
    dirty_count: u16,
    buffer_name: *const u8,
    buffer_name_len: usize,
    detail: *const u8,
    detail_len: usize,
    out: *mut MingaQuitDirectives,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out.is_null() {
            return false;
        }
        let Some(outcome) = ApplicationQuitOutcome::from_wire(outcome) else {
            return false;
        };
        // SAFETY: Caller guarantees both byte ranges are valid for the duration of this call.
        let (Some(buffer_name), Some(detail)) = (
            unsafe { bytes_from_raw(buffer_name, buffer_name_len) },
            unsafe { bytes_from_raw(detail, detail_len) },
        ) else {
            return false;
        };
        let response = ApplicationQuitResponse {
            request_id,
            outcome,
            dirty_count,
            buffer_name: buffer_name.to_vec(),
            detail: detail.to_vec(),
        };
        // SAFETY: `handle` is non-null and exclusively owned by this FFI call.
        let Some(directives) = unsafe { &mut *handle }.0.quit().receive(&response) else {
            return false;
        };
        // SAFETY: `out` was checked non-null.
        unsafe { *out = directives.into() };
        true
    }))
    .unwrap_or(false)
}

/// Writes the active quit attempt's request id (0 when none) and returns its phase: 0 idle, 1 waiting for startup, 2 awaiting the core's answer, 3 the core's prompt is asking, 4 proceeding. Returns 0 for null pointers.
///
/// # Safety
/// `handle` and `out_request_id` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_quit_phase(
    handle: *mut MingaCoreHandle,
    out_request_id: *mut u32,
) -> u8 {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_request_id.is_null() {
            return 0;
        }
        // SAFETY: `handle` is non-null and exclusively owned by this FFI call.
        let quit = unsafe { &mut *handle }.0.quit();
        let (phase, request_id) = if quit.awaiting_startup() {
            (1, 0)
        } else {
            match quit.phase() {
                QuitPhase::Idle => (0, 0),
                QuitPhase::Awaiting(id) => (2, id),
                QuitPhase::Deciding(id) => (3, id),
                QuitPhase::Proceeding(id) => (4, id),
            }
        };
        // SAFETY: `out_request_id` was checked non-null.
        unsafe { *out_request_id = request_id };
        phase
    }))
    .unwrap_or(0)
}

/// Frees the failure text owned by a `MingaQuitDirectives`.
///
/// # Safety
/// `directives.failure` must have come from this library and not yet been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_free_quit_directives(directives: MingaQuitDirectives) {
    // SAFETY: Caller guarantees the buffer came from this library and is not double-freed.
    unsafe { minga_core_free_bytes(directives.failure) };
}

/// Pops the next queued `{:packet, 4}` outbound packet into `out_buf`.
///
/// # Safety
/// `handle` and `out_buf` (when non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_take_outbound(
    handle: *mut MingaCoreHandle,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_buf.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and exclusively owned by this FFI call.
        let core = &mut unsafe { &mut *handle }.0;
        let Some(bytes) = core.take_outbound() else {
            return false;
        };
        // SAFETY: `out_buf` was checked non-null.
        unsafe { *out_buf = into_byte_buffer(bytes) };
        true
    }))
    .unwrap_or(false)
}

/// Frees a `MingaByteBuffer` returned by this library.
///
/// # Safety
/// `buf` must have been returned by this library and not previously freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_free_bytes(buf: MingaByteBuffer) {
    if buf.ptr.is_null() || buf.cap == 0 {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `buf` came from `into_byte_buffer` on a Rust `Vec<u8>` with exact `ptr`, `len`, `cap`.
        drop(unsafe { Vec::from_raw_parts(buf.ptr, buf.len, buf.cap) });
    }));
}

fn write_encoded(out_buf: *mut MingaByteBuffer, encoded: Option<Vec<u8>>) -> bool {
    if out_buf.is_null() {
        return false;
    }
    let Some(bytes) = encoded else {
        return false;
    };
    // SAFETY: `out_buf` was checked non-null.
    unsafe { *out_buf = into_byte_buffer(bytes) };
    true
}

/// Converts an optional C `MingaCapabilities` pointer into wire `Capabilities`.
///
/// # Safety
/// If `caps` is non-null, it must point to a valid `MingaCapabilities`.
unsafe fn capabilities_from_ffi(
    caps: *const MingaCapabilities,
) -> minga_wire::outbound::Capabilities {
    if caps.is_null() {
        default_macos_capabilities()
    } else {
        // SAFETY: `caps` was checked non-null and points to a valid `MingaCapabilities`.
        let c = unsafe { &*caps };
        let v3 = if c.has_v3 {
            Some((c.platform, c.presentation_boundary, c.focus_evidence))
        } else {
            None
        };
        make_capabilities(
            c.frontend_type,
            c.color_depth,
            c.unicode_width,
            c.image_support,
            c.float_support,
            c.text_rendering,
            c.semantic_ui,
            c.resource_policy_version,
            c.max_frame_bytes,
            c.max_frame_commands,
            c.max_window_rows,
            v3,
        )
    }
}

/// Encodes a `{:packet, 4}`-framed `ready` message.
///
/// # Safety
/// `caps` (if non-null) and `out_buf` (if non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_encode_ready(
    width: u16,
    height: u16,
    caps: *const MingaCapabilities,
    protocol_version: u16,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds `caps` validity when non-null.
        let capabilities = unsafe { capabilities_from_ffi(caps) };
        write_encoded(
            out_buf,
            encode_ready_packet4(width, height, capabilities, protocol_version),
        )
    }))
    .unwrap_or(false)
}

/// Encodes a `{:packet, 4}`-framed `ready` message with `text_inset` and echoed `conn_epoch`.
///
/// # Safety
/// `caps` (if non-null) and `out_buf` (if non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_encode_ready_with_epoch(
    width: u16,
    height: u16,
    caps: *const MingaCapabilities,
    protocol_version: u16,
    text_inset: u8,
    conn_epoch: u32,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller upholds `caps` validity when non-null.
        let capabilities = unsafe { capabilities_from_ffi(caps) };
        write_encoded(
            out_buf,
            encode_ready_with_epoch_packet4(
                width,
                height,
                capabilities,
                protocol_version,
                text_inset,
                conn_epoch,
            ),
        )
    }))
    .unwrap_or(false)
}

/// Encodes a `{:packet, 4}`-framed `key_press` message.
///
/// # Safety
/// `out_buf` (if non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_encode_key(
    codepoint: u32,
    modifiers: u8,
    seq: u32,
    offer: u64,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        write_encoded(
            out_buf,
            encode_key_packet4(codepoint, modifiers, seq, offer),
        )
    }))
    .unwrap_or(false)
}

/// Encodes a `{:packet, 4}`-framed `resize` message.
///
/// # Safety
/// `out_buf` (if non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_encode_resize(
    width: u16,
    height: u16,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        write_encoded(out_buf, encode_resize_packet4(width, height))
    }))
    .unwrap_or(false)
}

/// Encodes a `{:packet, 4}`-framed `mouse_event` message.
///
/// # Safety
/// `out_buf` (if non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_encode_mouse(
    row: i16,
    col: i16,
    button: u8,
    modifiers: u8,
    event_type: u8,
    click_count: u8,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        write_encoded(
            out_buf,
            encode_mouse_packet4(row, col, button, modifiers, event_type, click_count),
        )
    }))
    .unwrap_or(false)
}

/// Encodes a `{:packet, 4}`-framed `paste_event` message.
///
/// # Safety
/// `text_ptr` must be valid for `text_len` bytes when `text_len > 0`, and `out_buf` (if non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_encode_paste(
    text_ptr: *const u8,
    text_len: usize,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `bytes_from_raw` validates null/length invariants for the duration of this call.
        let Some(text) = (unsafe { bytes_from_raw(text_ptr, text_len) }) else {
            return false;
        };
        write_encoded(out_buf, encode_paste_packet4(text))
    }))
    .unwrap_or(false)
}

/// Encodes one `{:packet, 4}`-framed frontend-to-BEAM message from a `MingaOutboundMessage` descriptor.
///
/// Returns `false` when the descriptor names no message this frontend sends, holds a value outside a closed vocabulary, or a field does not fit its wire format.
///
/// # Safety
/// `message` (if non-null), every byte slice it references, the `list_len` `MingaBytes` at `list_ptr`, and `out_buf` (if non-null) must point to valid memory for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_encode_outbound(
    message: *const MingaOutboundMessage,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if message.is_null() {
            return false;
        }
        // SAFETY: `message` was checked non-null and the caller guarantees it points to a valid descriptor.
        let m = unsafe { &*message };
        // SAFETY: Each `bytes_from_raw` validates the null/length invariant for the duration of this call.
        let (Some(bytes_0), Some(bytes_1), Some(bytes_2), Some(bytes_3)) = (
            unsafe { bytes_from_raw(m.bytes_0.ptr, m.bytes_0.len) },
            unsafe { bytes_from_raw(m.bytes_1.ptr, m.bytes_1.len) },
            unsafe { bytes_from_raw(m.bytes_2.ptr, m.bytes_2.len) },
            unsafe { bytes_from_raw(m.bytes_3.ptr, m.bytes_3.len) },
        ) else {
            return false;
        };
        let list = if m.list_len == 0 {
            Vec::new()
        } else {
            if m.list_ptr.is_null() {
                return false;
            }
            // SAFETY: `list_ptr` is non-null and the caller guarantees `list_len` valid `MingaBytes` entries.
            let entries = unsafe { slice::from_raw_parts(m.list_ptr, m.list_len) };
            let mut list = Vec::with_capacity(entries.len());
            for entry in entries {
                // SAFETY: The caller guarantees each entry references valid memory for its length.
                let Some(item) = (unsafe { bytes_from_raw(entry.ptr, entry.len) }) else {
                    return false;
                };
                list.push(item);
            }
            list
        };
        let slots = OutboundSlots {
            opcode: m.opcode,
            action: m.action,
            kind: m.kind,
            u8s: [m.u8_0, m.u8_1, m.u8_2, m.u8_3],
            flags: [m.flag_0, m.flag_1, m.flag_2],
            u16s: [m.u16_0, m.u16_1, m.u16_2, m.u16_3],
            i32s: [m.i32_0, m.i32_1],
            u32s: [m.u32_0, m.u32_1, m.u32_2, m.u32_3, m.u32_4, m.u32_5],
            u64s: [m.u64_0, m.u64_1, m.u64_2, m.u64_3],
            bytes: [bytes_0, bytes_1, bytes_2, bytes_3],
            list,
        };
        write_encoded(
            out_buf,
            build_outbound(&slots).as_ref().and_then(encode_packet4),
        )
    }))
    .unwrap_or(false)
}

/// Frames an already encoded payload as one `{:packet, 4}` packet. Returns `false` when the payload is empty or larger than the protocol's packet limit.
///
/// # Safety
/// `ptr` must be valid for `len` bytes when `len > 0`, and `out_buf` (if non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_frame_packet(
    ptr: *const u8,
    len: usize,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: `bytes_from_raw` validates the null/length invariant for the duration of this call.
        let Some(payload) = (unsafe { bytes_from_raw(ptr, len) }) else {
            return false;
        };
        write_encoded(out_buf, frame_packet4(payload))
    }))
    .unwrap_or(false)
}
