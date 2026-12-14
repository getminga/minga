//! C ABI entry points for `minga-macos-core`.
//!
//! All `unsafe` code in this crate is confined to this module, with explicit
//! `// SAFETY:` comments and `std::panic::catch_unwind` guards at every FFI
//! boundary so panics never unwind across C/Swift frames.

#![allow(unsafe_code)]

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::slice;

use minga_model::pure::rows::StoreMode;
use minga_model::window::Window;
use minga_wire::generated::messages::Rect;
use minga_wire::generated::opcodes;

use crate::encode::{
    GuiActionArgs, default_macos_capabilities, encode_gui_action_packet4, encode_key_packet4,
    encode_mouse_packet4, encode_paste_packet4, encode_ready_packet4, encode_resize_packet4,
    encode_scroll_packet4, make_capabilities,
};
use crate::state::MingaCore;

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

/// Trivial C-ABI descriptor for encoding `gui_action` (0x07).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaGuiAction {
    pub action_code: u8,
    pub sub_kind: u8,
    pub u64_a: u64,
    pub u64_b: u64,
    pub u32_a: u32,
    pub u32_b: u32,
    pub i32_a: i32,
    pub u16_a: u16,
    pub u16_b: u16,
    pub u16_c: u16,
    pub u8_a: u8,
    pub flag_a: bool,
    pub bytes_a_ptr: *const u8,
    pub bytes_a_len: usize,
    pub bytes_b_ptr: *const u8,
    pub bytes_b_len: usize,
    pub bytes_c_ptr: *const u8,
    pub bytes_c_len: usize,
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
                    line_spacing_x100: sidecar.line_spacing_x100,
                }
            }
            None => MingaFontConfig {
                line_spacing_x100: sidecar.line_spacing_x100,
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
        let capabilities = if caps.is_null() {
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
        };
        write_encoded(
            out_buf,
            encode_ready_packet4(width, height, capabilities, protocol_version),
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

/// Encodes a `{:packet, 4}`-framed `scroll_batch` message.
///
/// # Safety
/// `out_buf` (if non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_encode_scroll(
    window_id: u16,
    delta_rows: i16,
    direction: u8,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        write_encoded(
            out_buf,
            encode_scroll_packet4(window_id, delta_rows, direction),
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

/// Encodes a `{:packet, 4}`-framed `gui_action` message.
///
/// # Safety
/// `action` (if non-null), its referenced byte slices, and `out_buf` (if non-null) must point to valid memory.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_encode_gui_action(
    action: *const MingaGuiAction,
    out_buf: *mut MingaByteBuffer,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if action.is_null() {
            return false;
        }
        // SAFETY: `action` was checked non-null and points to a valid `MingaGuiAction`.
        let a = unsafe { &*action };
        // SAFETY: Each `bytes_from_raw` validates null/length invariants for the duration of this call.
        let (Some(bytes_a), Some(bytes_b), Some(bytes_c)) = (
            unsafe { bytes_from_raw(a.bytes_a_ptr, a.bytes_a_len) },
            unsafe { bytes_from_raw(a.bytes_b_ptr, a.bytes_b_len) },
            unsafe { bytes_from_raw(a.bytes_c_ptr, a.bytes_c_len) },
        ) else {
            return false;
        };
        let args = GuiActionArgs {
            action_code: a.action_code,
            sub_kind: a.sub_kind,
            u64_a: a.u64_a,
            u64_b: a.u64_b,
            u32_a: a.u32_a,
            u32_b: a.u32_b,
            i32_a: a.i32_a,
            u16_a: a.u16_a,
            u16_b: a.u16_b,
            u16_c: a.u16_c,
            u8_a: a.u8_a,
            flag_a: a.flag_a,
            bytes_a,
            bytes_b,
            bytes_c,
        };
        write_encoded(out_buf, encode_gui_action_packet4(&args))
    }))
    .unwrap_or(false)
}
