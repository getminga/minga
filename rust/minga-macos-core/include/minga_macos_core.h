#ifndef MINGA_MACOS_CORE_H
#define MINGA_MACOS_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Opaque handle owning the Rust protocol assembler, committed editor model,
 * sidecar presentation metadata (font, line spacing, focus), and outbound
 * packet4 queue.
 *
 * Thread safety: A MingaCoreHandle is NOT thread-safe for concurrent mutation.
 * Confine all calls on a given handle to one serial queue or actor.
 *
 * Borrowed pointer lifetime: Any pointer returned by read accessors
 * (`MingaFontConfig.family_ptr`, `MingaWindowRowView.text_ptr`, or
 * `minga_core_registered_font`) borrows directly from the currently committed
 * model and remains valid ONLY until the next call to `minga_core_feed_bytes`
 * or `minga_core_free` on that handle. Do not retain borrowed pointers across
 * frame commits or handle teardown.
 */
typedef struct MingaCoreHandle MingaCoreHandle;

/**
 * Owned byte buffer returned by outbound encoders and queue drains.
 * Must be released with `minga_core_free_bytes`.
 */
typedef struct MingaByteBuffer {
    uint8_t *ptr;
    size_t len;
    size_t cap;
} MingaByteBuffer;

/**
 * Result summary populated by `minga_core_feed_bytes`.
 */
typedef struct MingaFeedStatus {
    /** True if stream framing succeeded; false on null handle/invalid slice or fatal framing error (e.g. packet length > MAX_PACKET_BYTES). */
    bool ok;
    /** Monotonic committed revision after this feed call (0 before the first committed frame). */
    uint64_t revision;
    /** Number of frames newly committed during this feed call. */
    uint32_t frames_committed;
    /** Number of frames rejected or ref-missed during this feed call (excluding silently dropped stale-generation frames). */
    uint32_t frames_rejected;
    /** Committed frame generation (0 when no frame has been committed). */
    uint32_t last_applied_generation;
    /** Committed frame_seq (0 when no frame has been committed). */
    uint32_t last_applied_frame_seq;
    /** True if `renderer_shutdown` was observed. */
    bool shutdown_requested;
    /** True if `protocol_error` was observed. */
    bool protocol_error;
} MingaFeedStatus;

/**
 * Committed frame identity (generation + frame_seq).
 */
typedef struct MingaFrameIdentity {
    bool has_identity;
    uint32_t generation;
    uint32_t frame_seq;
} MingaFrameIdentity;

/**
 * Summary of key RGB colors (0xRRGGBB) from the committed theme and window background.
 */
typedef struct MingaThemeSummary {
    bool has_theme;
    uint32_t editor_bg;
    uint32_t editor_fg;
    uint32_t accent;
    uint32_t selection_bg;
    uint32_t gutter_fg;
    uint32_t gutter_current_fg;
    bool has_window_bg;
    uint32_t window_bg;
} MingaThemeSummary;

/**
 * Active primary font configuration and line spacing.
 *
 * Borrowed `family_ptr` points to UTF-8 bytes (not null-terminated) inside the
 * handle and is valid until the next `minga_core_feed_bytes` or `minga_core_free`.
 */
typedef struct MingaFontConfig {
    bool has_font;
    const uint8_t *family_ptr;
    size_t family_len;
    uint16_t size;
    /** Wire FontWeight value (0=Thin .. 7=Black, 2=Regular). */
    uint8_t weight;
    bool ligatures;
    /** Line spacing multiplier * 100 (default 100 = 1.0x). */
    uint16_t line_spacing_x100;
} MingaFontConfig;

/**
 * Cell-grid rectangle matching wire `Rect`.
 */
typedef struct MingaRect {
    uint16_t row;
    uint16_t col;
    uint16_t width;
    uint16_t height;
} MingaRect;

/**
 * Metadata for one committed editor window.
 */
typedef struct MingaWindowMeta {
    uint16_t window_id;
    uint32_t content_epoch;
    /** 0 = windowed, 1 = resident, 2 = resident_wrapped. */
    uint8_t store_mode;
    bool active;
    bool has_geometry;
    MingaRect total_rect;
    MingaRect content_rect;
    MingaRect text_rect;
    MingaRect gutter_rect;
    MingaRect clip_rect;
    uint16_t viewport_rows;
    uint16_t viewport_cols;
    uint32_t viewport_top;
    uint16_t viewport_left;
    uint32_t viewport_total_lines;
    uint32_t viewport_visual_row_offset;
    uint32_t viewport_total_visual_rows;
    uint16_t line_number_width;
    uint16_t sign_col_width;
    bool cursor_visible;
    uint16_t cursor_row;
    uint16_t cursor_col;
    /** 0 = block, 1 = beam, 2 = underline. */
    uint8_t cursor_shape;
    uint16_t scroll_left;
    size_t row_count;
    bool has_anchor;
    uint64_t anchor_row;
    uint64_t anchor_line;
} MingaWindowMeta;

/**
 * Zero-copy view of one committed row inside a window's store.
 *
 * Borrowed `text_ptr` points directly to the UTF-8 bytes inside the committed
 * `RowContent` allocation (not null-terminated; NULL when `text_len == 0`) and
 * remains valid ONLY until the next `minga_core_feed_bytes` or `minga_core_free`.
 */
typedef struct MingaWindowRowView {
    const uint8_t *text_ptr;
    size_t text_len;
    /** 0=normal, 1=fold_start, 2=virtual, 3=block_decoration, 4=wrap_continuation. */
    uint8_t row_type;
    uint64_t row_id;
    uint32_t buf_line;
    uint32_t content_hash;
    uint32_t source_lines;
    size_t span_count;
    size_t inline_object_count;
} MingaWindowRowView;

/**
 * One highlight span on a window row.
 */
typedef struct MingaRowSpan {
    uint16_t start_col;
    uint16_t end_col;
    uint32_t fg;
    uint32_t bg;
    uint8_t attrs;
    uint8_t font_weight;
    uint8_t font_id;
} MingaRowSpan;

/**
 * Chrome summary published alongside the committed model (`minga-frontend-core::Chrome`).
 */
typedef struct MingaChromeSummary {
    bool has_focus_owner;
    uint8_t focus_surface;
    uint8_t focus_responder;
    uint32_t focus_window_id;
    uint32_t focus_generation;
    /** 0 = Unknown, 1 = Document, 2 = ActMenuBound, 3 = SubagentPeek, 4 = Other. */
    uint8_t commit_owner_kind;
    bool has_commit_owner_window_id;
    uint16_t commit_owner_window_id;
    bool has_commit_owner_presentation_id;
    uint64_t commit_owner_presentation_id;
    uint64_t commit_owner_aux_id;
    bool has_cursor_animation;
    bool cursor_animation_enabled;
    uint16_t line_spacing_x100;
    uint32_t last_input_seq;
    uint16_t needs_you_count;
    uint32_t open_surfaces_mask;
} MingaChromeSummary;

/**
 * Per-window chrome metadata (gutter layout, authorship presence, indent guides, presentation identity).
 */
typedef struct MingaWindowChromeMeta {
    bool has_gutter;
    bool gutter_active;
    uint16_t line_number_width;
    uint16_t sign_col_width;
    /** Wire LineNumberStyle value (0=Hybrid, 1=Absolute, 2=Relative, 3=None). */
    uint8_t line_number_style;
    bool has_cursor_line;
    uint32_t cursor_line;
    size_t gutter_entry_count;
    bool has_authorship;
    bool has_indent_guides;
    bool has_presentation_id;
    uint64_t presentation_id;
    uint64_t accessibility_generation;
} MingaWindowChromeMeta;

/**
 * Resolved authorship strand for a single source line in a window.
 */
typedef struct MingaAuthorshipStrand {
    /** Wire AuthorRole value (0=Pending, 1=Deletion, 2=Kept, 3=You, 4=Shared). */
    uint8_t role;
    uint64_t unit;
    uint32_t first_line;
    uint32_t first_column;
    uint32_t last_line;
    bool is_head;
    bool shared_with_user;
} MingaAuthorshipStrand;

/**
 * Queued post-frame or out-of-band side effect emitted by Chrome staging.
 * Release buffers with `minga_core_free_effect`.
 */
typedef struct MingaCoreEffect {
    /** 0=Title, 1=WindowBackground, 2=Clipboard, 3=Font, 4=FontFallback, 5=ProtocolError, 6=QuitResponse, 7=AgentDesktopNotification, 8=Shutdown, 9=NeedsYouCount. */
    uint8_t kind;
    uint32_t u32_arg;
    uint32_t u32_aux;
    MingaByteBuffer text_buf;
    MingaByteBuffer detail_buf;
} MingaCoreEffect;

/**
 * Frontend capabilities sent in the `ready` handshake.
 */
typedef struct MingaCapabilities {
    uint8_t frontend_type;
    uint8_t color_depth;
    uint8_t unicode_width;
    uint8_t image_support;
    uint8_t float_support;
    uint8_t text_rendering;
    uint8_t semantic_ui;
    uint8_t resource_policy_version;
    uint32_t max_frame_bytes;
    uint32_t max_frame_commands;
    uint32_t max_window_rows;
    bool has_v3;
    uint8_t platform;
    uint8_t presentation_boundary;
    uint8_t focus_evidence;
} MingaCapabilities;

/**
 * Trivial C-ABI descriptor for encoding `gui_action` (0x07) payloads.
 *
 * Set `action_code` to one of the `GUI_ACTION_*` wire codes (`docs/protocol_schema.toml`)
 * and populate the relevant typed fields for that action.
 */
typedef struct MingaGuiAction {
    uint8_t action_code;
    uint8_t sub_kind;
    uint64_t u64_a;
    uint64_t u64_b;
    uint32_t u32_a;
    uint32_t u32_b;
    int32_t i32_a;
    uint16_t u16_a;
    uint16_t u16_b;
    uint16_t u16_c;
    uint8_t u8_a;
    bool flag_a;
    const uint8_t *bytes_a_ptr;
    size_t bytes_a_len;
    const uint8_t *bytes_b_ptr;
    size_t bytes_b_len;
    const uint8_t *bytes_c_ptr;
    size_t bytes_c_len;
} MingaGuiAction;

/* --- Session lifecycle --- */

/** Creates a new session handle. Returns NULL only on panic or allocation failure. */
MingaCoreHandle *minga_core_new(void);

/** Frees a session handle created by `minga_core_new`. Safe to call with NULL. */
void minga_core_free(MingaCoreHandle *handle);

/* --- Protocol constants --- */

/** Returns the wire protocol version compiled into `minga-wire`. */
uint16_t minga_core_protocol_version(void);

/** Returns default macOS GUI capabilities (format 2). */
MingaCapabilities minga_core_default_macos_capabilities(void);

/* --- Inbound {:packet, 4} stream ingestion --- */

/**
 * Feeds raw bytes from BEAM stdout (`{:packet, 4}` stream) into the core.
 *
 * Buffers partial packets across calls, decodes complete packets, applies frame
 * transactions atomically through `minga_model::Model`, increments the monotonic
 * revision on each newly committed frame, and queues `frame_applied` /
 * `frame_rejected` / `window_ref_miss` packet4 responses into the outbound queue.
 *
 * Returns `true` if stream framing succeeded, or `false` on invalid arguments
 * or a fatal stream framing error (such as packet length > MAX_PACKET_BYTES).
 */
bool minga_core_feed_bytes(
    MingaCoreHandle *handle,
    const uint8_t *ptr,
    size_t len,
    MingaFeedStatus *out_status
);

/* --- Committed state accessors --- */

/** Returns the monotonic revision of the committed model (0 before first frame). */
uint64_t minga_core_revision(const MingaCoreHandle *handle);

/** Returns the committed frame identity (generation + frame_seq). */
MingaFrameIdentity minga_core_frame_identity(const MingaCoreHandle *handle);

/** Returns the summary of committed theme colors and window background. */
MingaThemeSummary minga_core_theme_summary(const MingaCoreHandle *handle);

/** Looks up one theme slot color (0xRRGGBB). Returns false if unset or handle is NULL. */
bool minga_core_theme_rgb(const MingaCoreHandle *handle, uint8_t slot_id, uint32_t *out_rgb);

/** Returns the active font configuration (family_ptr borrowed from handle). */
MingaFontConfig minga_core_font(const MingaCoreHandle *handle);

/**
 * Looks up a secondary font registered via `register_font` (0x52).
 * Borrowed `out_ptr` is valid until the next `minga_core_feed_bytes` or `minga_core_free`.
 */
bool minga_core_registered_font(
    const MingaCoreHandle *handle,
    uint8_t font_id,
    const uint8_t **out_ptr,
    size_t *out_len
);

/** Returns the number of committed windows. */
size_t minga_core_window_count(const MingaCoreHandle *handle);

/** Populates `out_meta` for the window at `window_index` (ascending window_id order). */
bool minga_core_window_meta(
    const MingaCoreHandle *handle,
    size_t window_index,
    MingaWindowMeta *out_meta
);

/** Populates `out_meta` for the window with `window_id`. */
bool minga_core_window_meta_by_id(
    const MingaCoreHandle *handle,
    uint16_t window_id,
    MingaWindowMeta *out_meta
);

/** Returns the number of rows in `window_id`'s store (0 if window not found). */
size_t minga_core_window_row_count(const MingaCoreHandle *handle, uint16_t window_id);

/**
 * Populates `out_row` with metadata and a zero-copy borrowed pointer to the
 * row's UTF-8 bytes in `window_id`'s committed `RowStore`.
 *
 * Borrowed `out_row->text_ptr` is valid until the next `minga_core_feed_bytes`
 * or `minga_core_free`.
 */
bool minga_core_window_row(
    const MingaCoreHandle *handle,
    uint16_t window_id,
    size_t row_index,
    MingaWindowRowView *out_row
);

/** Populates `out_span` for `span_index` on `row_index` of `window_id`. */
bool minga_core_window_row_span(
    const MingaCoreHandle *handle,
    uint16_t window_id,
    size_t row_index,
    size_t span_index,
    MingaRowSpan *out_span
);

/* --- Shared chrome, authorship, effects, and quit handshake --- */

/** Returns the committed chrome summary (focus, commit owner, cursor animation, spacing, open surfaces). */
MingaChromeSummary minga_core_chrome_summary(const MingaCoreHandle *handle);

/** Populates per-window chrome metadata for `window_id`. Returns false if `window_id` has no chrome. */
bool minga_core_window_chrome(
    const MingaCoreHandle *handle,
    uint16_t window_id,
    MingaWindowChromeMeta *out_meta
);

/** Resolves the authorship strand at `buf_line` for `window_id`. Returns false if no strand covers that line. */
bool minga_core_window_authorship_strand(
    const MingaCoreHandle *handle,
    uint16_t window_id,
    uint32_t buf_line,
    bool pin,
    bool continuation,
    MingaAuthorshipStrand *out_strand
);

/** Pops the next queued effect into `out_effect`. Returns false when the effect queue is empty. */
bool minga_core_take_effect(MingaCoreHandle *handle, MingaCoreEffect *out_effect);

/** Frees buffers owned by a `MingaCoreEffect`. Safe on empty/zero structs. */
void minga_core_free_effect(MingaCoreEffect effect);

/** Begins a quit handshake, writing the request ID to `out_request_id`. Returns false if one is already active. */
bool minga_core_quit_begin(MingaCoreHandle *handle, uint32_t *out_request_id);

/** Marks the active quit request as failed to send so the next close attempt can retry. */
void minga_core_quit_failed(MingaCoreHandle *handle);

/** Returns true if the BEAM has confirmed quit is proceeding. */
bool minga_core_quit_proceeding(const MingaCoreHandle *handle);

/* --- Outbound queue & packet4 encoders --- */

/**
 * Pops the next queued `{:packet, 4}`-framed response (e.g. `frame_applied`,
 * `frame_rejected`, `window_ref_miss`) into `out_buf`.
 * Returns `false` if the queue is empty or an argument is invalid.
 * Non-empty buffers must be freed with `minga_core_free_bytes`.
 */
bool minga_core_take_outbound(MingaCoreHandle *handle, MingaByteBuffer *out_buf);

/** Frees a `MingaByteBuffer` returned by this library. Safe on empty/zero buffers. */
void minga_core_free_bytes(MingaByteBuffer buf);

/** Encodes a `{:packet, 4}`-framed `ready` (0x03) packet. If `caps` is NULL, uses macOS defaults. If `protocol_version` is 0, uses `minga_core_protocol_version()`. */
bool minga_core_encode_ready(
    uint16_t width,
    uint16_t height,
    const MingaCapabilities *caps,
    uint16_t protocol_version,
    MingaByteBuffer *out_buf
);

/** Encodes a `{:packet, 4}`-framed `key_press` (0x01) packet. `offer == 0` omits the offer tail. */
bool minga_core_encode_key(
    uint32_t codepoint,
    uint8_t modifiers,
    uint32_t seq,
    uint64_t offer,
    MingaByteBuffer *out_buf
);

/** Encodes a `{:packet, 4}`-framed `resize` (0x02) packet. */
bool minga_core_encode_resize(
    uint16_t width,
    uint16_t height,
    MingaByteBuffer *out_buf
);

/** Encodes a `{:packet, 4}`-framed `mouse_event` (0x04) packet. */
bool minga_core_encode_mouse(
    int16_t row,
    int16_t col,
    uint8_t button,
    uint8_t modifiers,
    uint8_t event_type,
    uint8_t click_count,
    MingaByteBuffer *out_buf
);

/** Encodes a `{:packet, 4}`-framed `scroll_batch` (0x09) packet (`direction`: 0 = down, 1 = up). */
bool minga_core_encode_scroll(
    uint16_t window_id,
    int16_t delta_rows,
    uint8_t direction,
    uint8_t flags,
    uint32_t seq,
    uint32_t anchor_line,
    uint16_t anchor_offset,
    uint64_t buffer_sequence,
    uint32_t authoritative_scroll_seq,
    uint32_t fold_generation,
    MingaByteBuffer *out_buf
);

/** Encodes a `{:packet, 4}`-framed `paste_event` (0x06) packet. Fails if `text_len > 65535`. */
bool minga_core_encode_paste(
    const uint8_t *text_ptr,
    size_t text_len,
    MingaByteBuffer *out_buf
);

/** Encodes a `{:packet, 4}`-framed `gui_action` (0x07) packet from a `MingaGuiAction` descriptor. */
bool minga_core_encode_gui_action(
    const MingaGuiAction *action,
    MingaByteBuffer *out_buf
);

#ifdef __cplusplus
}
#endif

#endif /* MINGA_MACOS_CORE_H */
