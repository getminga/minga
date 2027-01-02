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
    /**
     * 0=Title, 1=WindowBackground, 2=Clipboard, 3=Font, 4=FontFallback, 5=ProtocolError, 6=QuitResponse, 7=AgentDesktopNotification, 8=Shutdown, 9=NeedsYouCount, 10=ResetProbe, 11=ExtensionRuntime,
     * 12=LinkCursor (`u32_arg` 1 when active),
     * 13=RegisterFont (`u32_arg` the font id, `text_buf` the family the committed model holds; empty means the primary font),
     * 14=PresentationOperation (`u64_arg` the operation id, `u64_aux` the target token, `u32_arg` the application revision, `u32_aux` the window id in its low 16 bits and the postcondition wire byte above them),
     * 15=FileDialog (`u32_arg` the request id, `u32_aux` the request type wire byte, with 0x100 set when `text_buf`, the suggested path, is exactly what the BEAM sent rather than shown with U+FFFD),
     * 16=FileLocation (`u32_arg` the kind wire byte, `u32_aux` 1 when `text_buf` is a path the shell may act on, 0 when it is only display text: not UTF-8, not absolute, or holding a NUL),
     * 17=DropResult (`u32_arg` the drop id, `u32_aux` the outcome wire byte, `text_buf` the announcement, with U+FFFD where it was not UTF-8).
     */
    uint8_t kind;
    uint32_t u32_arg;
    uint32_t u32_aux;
    MingaByteBuffer text_buf;
    MingaByteBuffer detail_buf;
    /** ExtensionRuntime only: the payload as sent; `text_buf` is the extension id and `detail_buf` the channel. */
    MingaByteBuffer payload_buf;
    /** PresentationOperation only. */
    uint64_t u64_arg;
    uint64_t u64_aux;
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
 * A borrowed byte slice passed into an encoder. `ptr` may be NULL only when `len` is 0.
 */
typedef struct MingaBytes {
    const uint8_t *ptr;
    size_t len;
} MingaBytes;

/**
 * C-ABI descriptor for one frontend-to-BEAM message.
 *
 * `opcode` names the `frontend_to_beam` message, `action` the `gui_action` code when
 * `opcode` is 0x07, and `kind` the variant where a message has several. Each field sits in a
 * numbered slot of its type; `rust/minga-macos-core/src/outbound.rs` documents the slots of
 * every message. Unused slots are zero or empty. The Rust core owns the field order, widths,
 * length prefixes and framing.
 */
typedef struct MingaOutboundMessage {
    uint8_t opcode;
    uint8_t action;
    uint8_t kind;
    uint8_t u8_0, u8_1, u8_2, u8_3;
    bool flag_0, flag_1, flag_2;
    uint16_t u16_0, u16_1, u16_2, u16_3;
    int32_t i32_0, i32_1;
    uint32_t u32_0, u32_1, u32_2, u32_3, u32_4, u32_5;
    uint64_t u64_0, u64_1, u64_2, u64_3;
    MingaBytes bytes_0, bytes_1, bytes_2, bytes_3;
    const MingaBytes *list_ptr;
    size_t list_len;
} MingaOutboundMessage;

/* --- Session lifecycle --- */

/** Creates a new session handle. Returns NULL only on panic or allocation failure. */
MingaCoreHandle *minga_core_new(void);

/** Frees a session handle created by `minga_core_new`. Safe to call with NULL. */
void minga_core_free(MingaCoreHandle *handle);

/** Resets admission identity and quit handshake after `reset_probe` while preserving committed content until replacement publishes. */
void minga_core_reset_connection(MingaCoreHandle *handle);

/* --- Protocol constants --- */

/** Returns the wire protocol version compiled into `minga-wire`. */
uint16_t minga_core_protocol_version(void);

/** Returns default macOS GUI capabilities (format 2). */
MingaCapabilities minga_core_default_macos_capabilities(void);

/* --- Inbound {:packet, 4} stream ingestion --- */

/**
 * Reader-thread framer for one connection. It splits the BEAM's `{:packet, 4}`
 * stream and decodes each packet into deliveries. Confine each framer to one
 * thread; a new connection gets a new framer.
 */
typedef struct MingaInboundFramer MingaInboundFramer;

/** Deliveries decoded from one packet, owned until `minga_core_receive` or `minga_deliveries_free`. */
typedef struct MingaDeliveries MingaDeliveries;

/** One frame the core settled through `minga_core_settle_step`. */
typedef struct MingaSettlement {
    /** 0 dropped (no status sent), 1 frame_applied, 2 frame_rejected, 3 window_ref_miss. */
    uint8_t status;
    uint32_t generation;
    uint32_t frame_seq;
    uint32_t base_frame_seq;
    uint32_t last_applied_frame_seq;
    /** FrameRejectionReason wire byte for status 2. */
    uint8_t reason;
    /** FrameRejectionDisposition wire byte for status 2. */
    uint8_t disposition;
    /** The missed window for status 3. */
    uint16_t window_id;
    /** The input_seq the frame's commit_frame echoed; 0 for a failed transaction. */
    uint32_t input_seq;
    /** The presentation_target the settled frame sent, whether or not it committed; false for a failed transaction. */
    bool has_presentation_target;
    uint64_t presentation_target_token;
    uint16_t presentation_target_window_id;
    uint32_t presentation_target_revision;
    bool presentation_target_focus_required;
} MingaSettlement;

/** Creates a framer refusing packets longer than `max_packet_bytes` (capped at the wire maximum). */
MingaInboundFramer *minga_framer_new(size_t max_packet_bytes);

/** The ceilings an open transaction may grow to while a framer retains it. */
typedef struct MingaTransactionLimits {
    uint64_t commands;
    uint64_t staged_bytes;
    /** Encoded bytes from begin_frame through the latest command, against the advertised frame byte limit. */
    uint64_t wire_bytes;
    uint64_t rows;
    uint64_t spans;
    uint64_t overlays;
    uint64_t splice_entries;
    uint64_t locator_entries;
} MingaTransactionLimits;

/** Writes the production transaction limits to `out`. Safe with NULL. */
void minga_transaction_limits_default(MingaTransactionLimits *out);

/** Creates a framer whose open transactions may grow only to `*limits` (NULL: the production limits). Tests use it to reach the limits with small frames. */
MingaInboundFramer *minga_framer_new_with_limits(size_t max_packet_bytes, const MingaTransactionLimits *limits);

/** Writes the identity of the transaction the framer holds open, waiting for its commit_frame, and returns true; false between frames or for NULL arguments. */
bool minga_framer_open_transaction(const MingaInboundFramer *framer, uint32_t *out_generation, uint32_t *out_frame_seq);

/** Frees a framer. Safe with NULL. */
void minga_framer_free(MingaInboundFramer *framer);

/** Appends bytes read from the BEAM. Invalidates any payload pointer the framer returned. */
bool minga_framer_push(MingaInboundFramer *framer, const uint8_t *ptr, size_t len);

/**
 * Takes the next complete packet. Returns 0 when more bytes are needed, 1 for a
 * packet, and 2 when a length prefix is over the limit (written to
 * `out_declared_len`); after 2 the connection must end.
 *
 * For a packet, `out_payload` borrows its payload until the next
 * `minga_framer_push` or `minga_framer_free`, and `out_deliveries` receives an
 * owned handle.
 */
uint8_t minga_framer_next_packet(
    MingaInboundFramer *framer,
    const uint8_t **out_payload,
    size_t *out_payload_len,
    MingaDeliveries **out_deliveries,
    uint32_t *out_declared_len
);

/** Frees deliveries that were never received. Safe with NULL. */
void minga_deliveries_free(MingaDeliveries *deliveries);

/** Takes ownership of one packet's deliveries; they wait for `minga_core_settle_step`. */
void minga_core_receive(MingaCoreHandle *handle, MingaDeliveries *deliveries);

/**
 * Settles the next waiting delivery: the core alone decides whether a frame
 * commits and queues its status and effects. Swift passes no verdict.
 *
 * Returns 0 when nothing is waiting, 1 when out-of-band commands queued their
 * effects, 2 when a frame was settled into `out`, 255 on invalid arguments.
 */
uint8_t minga_core_settle_step(MingaCoreHandle *handle, MingaSettlement *out);

/** Drops the replaced connection's committed frames, chrome, deliveries, statuses and effects; keeps the quit handshake. */
void minga_core_replace_connection(MingaCoreHandle *handle);

/**
 * Settling a packet ahead of time on the reader thread (#5804).
 *
 * The reader thread settles each packet on a MingaCoreFork, a copy of the
 * session's state, into a MingaPreparedPacket. Nothing is committed there. The
 * main thread installs each step with minga_core_install, which takes the
 * step's state only while the session's own state is the one the step was
 * settled on; otherwise it hands the rest of the packet's deliveries to the
 * session with minga_core_receive_prepared and settles them with
 * minga_core_settle_step. A fork never changes, and a prepared packet is used
 * by one thread at a time.
 */
typedef struct MingaCoreFork MingaCoreFork;
typedef struct MingaPreparedPacket MingaPreparedPacket;

/** A copy of the session's current state, freed with minga_core_fork_free. NULL for NULL. */
MingaCoreFork *minga_core_fork(const MingaCoreHandle *handle);

/** Frees a fork. Safe with NULL. */
void minga_core_fork_free(MingaCoreFork *fork);

/** The token naming the state a fork holds (0 for NULL). Every settlement, reset and replaced connection gives a state a new token, and none repeats. */
uint64_t minga_core_fork_token(const MingaCoreFork *fork);

/** The token naming the session's current state (0 for NULL). */
uint64_t minga_core_token(const MingaCoreHandle *handle);

/** Settles one packet's deliveries on a copy of `fork`. Takes ownership of `deliveries`. Free the result with minga_prepared_packet_free. */
MingaPreparedPacket *minga_core_fork_prepare(const MingaCoreFork *fork, MingaDeliveries *deliveries);

/** Frees a prepared packet. Safe with NULL. */
void minga_prepared_packet_free(MingaPreparedPacket *packet);

/** The number of steps (one per delivery) in the packet. */
size_t minga_prepared_packet_step_count(const MingaPreparedPacket *packet);

/** What step `index` did: 1 commands outside a transaction, 2 a settled frame written into `out`, 255 invalid arguments. */
uint8_t minga_prepared_packet_step(const MingaPreparedPacket *packet, size_t index, MingaSettlement *out);

/** Pops the next effect step `index` queued; free it with minga_core_free_effect. False when none is left. */
bool minga_prepared_packet_take_effect(MingaPreparedPacket *packet, size_t index, struct MingaCoreEffect *out_effect);

/** Pops the next {:packet, 4} status step `index` queued; free it with minga_core_free_bytes. False when none is left. */
bool minga_prepared_packet_take_outbound(MingaPreparedPacket *packet, size_t index, MingaByteBuffer *out_buf);

/** The chrome step `index` left, freed with minga_chrome_snapshot_free. */
struct MingaChromeSnapshot *minga_prepared_packet_chrome_snapshot(const MingaPreparedPacket *packet, size_t index);

/** The editor step `index` left, freed with minga_editor_snapshot_free. */
struct MingaEditorSnapshot *minga_prepared_packet_editor_snapshot(const MingaPreparedPacket *packet, size_t index);

/** The agent conversation step `index` left, freed with minga_conversation_snapshot_free. */
struct MingaConversationSnapshot *minga_prepared_packet_conversation_snapshot(const MingaPreparedPacket *packet, size_t index);

/** The state the packet's last step left, as a new fork for the reader's next packet. */
MingaCoreFork *minga_prepared_packet_result_fork(const MingaPreparedPacket *packet);

/** Installs step `index` into the session when the session's state is the one the step was settled on and no delivery waits. Returns whether it did; false changes nothing. */
bool minga_core_install(MingaCoreHandle *handle, const MingaPreparedPacket *packet, size_t index);

/** Hands the session the packet's deliveries from step `from` on, to settle with minga_core_settle_step. A delivery is handed over at most once. */
void minga_core_receive_prepared(MingaCoreHandle *handle, MingaPreparedPacket *packet, size_t from);

/**
 * Test seam: feeds raw bytes from BEAM stdout (`{:packet, 4}` stream) into the
 * core and settles every frame. The app frames on its
 * reader thread and settles with `minga_core_settle_step`.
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

/* --- Chrome snapshots --- */

/**
 * The chrome one published frame left, shared with the session that published it. It never changes: later
 * frames replace the session's chrome, not this one. Every pointer an accessor returns borrows from it and
 * stays valid until `minga_chrome_snapshot_free`, even after the session is freed.
 */
typedef struct MingaChromeSnapshot MingaChromeSnapshot;

/** One window's committed authorship, borrowed from a `MingaChromeSnapshot`. */
typedef struct MingaAuthorship MingaAuthorship;

/** The committed `gui_focus_owner` (0xAA). */
typedef struct MingaFocusOwner {
    uint8_t responder;
    uint8_t surface;
    uint32_t window_id;
    uint32_t generation;
} MingaFocusOwner;

/** The committed `gui_search_state`. `query_ptr` borrows the query's UTF-8 bytes from the snapshot. */
typedef struct MingaSearchState {
    bool active;
    uint32_t match_count;
    uint32_t current_index;
    uint8_t flags;
    const uint8_t *query_ptr;
    size_t query_len;
    uint32_t session_id;
    uint32_t acknowledged_edit_seq;
    uint8_t status;
} MingaSearchState;

/** Returns the chrome the session's last published frame left as a new snapshot the caller frees with `minga_chrome_snapshot_free`. NULL when `handle` is NULL. */
MingaChromeSnapshot *minga_core_chrome_snapshot(const MingaCoreHandle *handle);

/** Frees a snapshot. Safe with NULL. No pointer borrowed from it may be used afterwards. */
void minga_chrome_snapshot_free(MingaChromeSnapshot *snapshot);

/** Writes the focus owner. Returns false when no frame since the last keyframe named one. */
bool minga_chrome_snapshot_focus_owner(const MingaChromeSnapshot *snapshot, MingaFocusOwner *out);

/** Whether `snapshot` holds the very focus owner command `previous` holds (no frame between them named it again). NULL `previous` is the empty chrome. */
bool minga_chrome_snapshot_same_focus_owner(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** Writes the search state, borrowing its query from the snapshot. Returns false when no frame since the last keyframe sent one. */
bool minga_chrome_snapshot_search_state(const MingaChromeSnapshot *snapshot, MingaSearchState *out);

/** Whether `snapshot` holds the very search state command `previous` holds (no frame between them sent it again). NULL `previous` is the empty chrome. */
bool minga_chrome_snapshot_same_search_state(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** Borrows `window_id`'s committed authorship, or NULL when its gutter carries none. */
const MingaAuthorship *minga_chrome_snapshot_authorship(const MingaChromeSnapshot *snapshot, uint16_t window_id);

/** The authorship's revision. 0 for NULL. */
uint64_t minga_authorship_revision(const MingaAuthorship *authorship);

/** Whether the authorship has no regions. True for NULL. */
bool minga_authorship_is_empty(const MingaAuthorship *authorship);

/** Resolves the strand on source line `buf_line` (`pin`: the first source row a pane shows; `continuation`: a wrapped row's later part). Returns false when no strand covers it. */
bool minga_authorship_mark(
    const MingaAuthorship *authorship,
    uint32_t buf_line,
    bool pin,
    bool continuation,
    MingaAuthorshipStrand *out_strand
);

/** Borrows the label of authored unit `unit`. Returns false for unit 0 or a unit with no label. */
bool minga_authorship_unit_label(const MingaAuthorship *authorship, uint64_t unit, const uint8_t **out_ptr, size_t *out_len);

/* --- Chrome snapshots: keyboard overlays ---
 *
 * Each surface has a header accessor that writes its scalars and child counts, indexed child accessors
 * for its rows, and a `same_*` check: whether `snapshot` holds the very command `previous` holds, so no
 * frame between them sent it again (NULL `previous` is the empty chrome). Every `MingaBytes` and
 * `match_positions` pointer borrows from the snapshot until `minga_chrome_snapshot_free`; strings are the
 * BEAM's bytes, unchecked. A header accessor returns false while its surface is hidden.
 */

/** The open which-key panel from `gui_which_key_panel` (0xB8). */
typedef struct MingaWhichKey {
    MingaBytes path;
    MingaBytes count;
    uint8_t count_tone;
    size_t crumb_count;
    size_t hint_count;
    size_t entry_count;
} MingaWhichKey;

typedef struct MingaWhichKeyCrumb {
    MingaBytes key;
    MingaBytes label;
    MingaBytes path;
} MingaWhichKeyCrumb;

typedef struct MingaWhichKeyHint {
    MingaBytes key;
    MingaBytes label;
} MingaWhichKeyHint;

/** One which-key row. `icon` is the BEAM-authored semantic icon name, or empty. */
typedef struct MingaWhichKeyEntry {
    uint8_t kind;
    MingaBytes key;
    uint32_t codepoint;
    uint8_t modifiers;
    MingaBytes label;
    MingaBytes section;
    MingaBytes count;
    uint8_t count_tone;
    MingaBytes platform_key;
    MingaBytes icon;
} MingaWhichKeyEntry;

bool minga_chrome_snapshot_which_key(const MingaChromeSnapshot *snapshot, MingaWhichKey *out);
bool minga_chrome_snapshot_which_key_crumb(const MingaChromeSnapshot *snapshot, size_t index, MingaWhichKeyCrumb *out);
bool minga_chrome_snapshot_which_key_hint(const MingaChromeSnapshot *snapshot, size_t index, MingaWhichKeyHint *out);
bool minga_chrome_snapshot_which_key_entry(const MingaChromeSnapshot *snapshot, size_t index, MingaWhichKeyEntry *out);
bool minga_chrome_snapshot_same_which_key(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** The open minibuffer (`gui_minibuffer`, 0x7F). `mode` is its wire byte. */
typedef struct MingaMinibuffer {
    uint8_t mode;
    uint16_t cursor_pos;
    MingaBytes prompt;
    MingaBytes input;
    MingaBytes context;
    uint16_t selected_index;
    uint16_t total_candidates;
    size_t candidate_count;
    uint32_t generation;
} MingaMinibuffer;

/** One minibuffer candidate with its id. `match_positions` borrows `match_position_count` values. */
typedef struct MingaMinibufferCandidate {
    uint8_t match_score;
    MingaBytes label;
    MingaBytes description;
    MingaBytes annotation;
    const uint16_t *match_positions;
    size_t match_position_count;
    MingaBytes id;
} MingaMinibufferCandidate;

bool minga_chrome_snapshot_minibuffer(const MingaChromeSnapshot *snapshot, MingaMinibuffer *out);
bool minga_chrome_snapshot_minibuffer_candidate(const MingaChromeSnapshot *snapshot, size_t index, MingaMinibufferCandidate *out);
bool minga_chrome_snapshot_same_minibuffer(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** The open act menu (`gui_act_menu`, 0xB1). */
typedef struct MingaActMenu {
    uint64_t offer_id;
    uint8_t role;
    bool bound_keys;
    uint16_t anchor_row;
    uint16_t anchor_column;
    uint16_t selected;
    MingaBytes title;
    MingaBytes query;
    size_t lead_count;
    size_t row_count;
} MingaActMenu;

typedef struct MingaActMenuRow {
    uint16_t id;
    MingaBytes key;
    MingaBytes label;
    MingaBytes hint;
    MingaBytes detail;
    MingaBytes section;
    bool destructive;
} MingaActMenuRow;

bool minga_chrome_snapshot_act_menu(const MingaChromeSnapshot *snapshot, MingaActMenu *out);
/** Writes row `index` of the lead rows when `lead`, otherwise of the other rows. */
bool minga_chrome_snapshot_act_menu_row(const MingaChromeSnapshot *snapshot, bool lead, size_t index, MingaActMenuRow *out);
bool minga_chrome_snapshot_same_act_menu(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** The open picker (`gui_picker`, 0x77). `selected_index` and `selected_item_id` include a selection merged since its command. */
typedef struct MingaPicker {
    uint16_t selected_index;
    uint16_t filtered_count;
    uint16_t total_count;
    bool has_preview;
    MingaBytes title;
    uint32_t activation_generation;
    uint32_t list_revision;
    uint8_t presentation;
    MingaBytes query;
    uint32_t query_generation;
    uint32_t acknowledged_query_edit_seq;
    MingaBytes mode_prefix;
    uint8_t load_status;
    MingaBytes load_message;
    bool has_empty;
    bool list_keys;
    bool enter_selects;
    size_t item_count;
    size_t key_count;
    size_t hint_count;
    uint32_t selected_item_id;
    uint8_t row_layout;
    uint8_t label_style;
    MingaBytes placeholder;
    size_t item_column_count;
    size_t group_notice_count;
} MingaPicker;

/** One picker row. `match_positions` borrows `match_position_count` values. */
typedef struct MingaPickerItem {
    uint32_t icon_color;
    uint8_t flags;
    MingaBytes label;
    MingaBytes description;
    MingaBytes annotation;
    const uint16_t *match_positions;
    size_t match_position_count;
    uint32_t activation_id;
    MingaBytes status;
    uint8_t status_tone;
    MingaBytes group;
    MingaBytes subgroup;
} MingaPickerItem;

/** One key the BEAM resolved in the picker's scope. `preview` is its `picker_key_preview` byte. */
typedef struct MingaPickerKey {
    uint32_t codepoint;
    uint8_t modifiers;
    uint8_t preview;
} MingaPickerKey;

typedef struct MingaKeyHint {
    MingaBytes keys;
    MingaBytes word;
} MingaKeyHint;

typedef struct MingaEmptyList {
    MingaBytes glyph;
    MingaBytes title;
    MingaBytes why;
    uint8_t selected;
    size_t action_count;
} MingaEmptyList;

typedef struct MingaEmptyListAction {
    MingaBytes id;
    MingaBytes key;
    MingaBytes label;
} MingaEmptyListAction;

/** One picker row's optional comparable detail columns keyed by 0-based `item_index` (section 0x0C). */
typedef struct MingaPickerItemColumns {
    uint16_t item_index;
    MingaBytes primary;
    MingaBytes secondary;
    MingaBytes tertiary;
} MingaPickerItemColumns;

/** One non-selectable group notice shown under a matching group header (section 0x0D). */
typedef struct MingaPickerGroupNotice {
    MingaBytes group;
    MingaBytes status;
    uint8_t status_tone;
    MingaBytes message;
} MingaPickerGroupNotice;

bool minga_chrome_snapshot_picker(const MingaChromeSnapshot *snapshot, MingaPicker *out);
bool minga_chrome_snapshot_picker_item(const MingaChromeSnapshot *snapshot, size_t index, MingaPickerItem *out);
bool minga_chrome_snapshot_picker_item_columns(const MingaChromeSnapshot *snapshot, size_t index, MingaPickerItemColumns *out);
bool minga_chrome_snapshot_picker_group_notice(const MingaChromeSnapshot *snapshot, size_t index, MingaPickerGroupNotice *out);
bool minga_chrome_snapshot_picker_key(const MingaChromeSnapshot *snapshot, size_t index, MingaPickerKey *out);
bool minga_chrome_snapshot_picker_hint(const MingaChromeSnapshot *snapshot, size_t index, MingaKeyHint *out);
/** Writes the picker's empty state. Returns false when the picker is closed or offers results. */
bool minga_chrome_snapshot_picker_empty(const MingaChromeSnapshot *snapshot, MingaEmptyList *out);
bool minga_chrome_snapshot_picker_empty_action(const MingaChromeSnapshot *snapshot, size_t index, MingaEmptyListAction *out);
/** Whether both hold the picker of the very same `gui_picker` command; a selection merged since does not count. */
bool minga_chrome_snapshot_same_picker(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
/** Writes the `gui_picker_selection` sent since the last picker command, as sent. Returns false when none was. */
bool minga_chrome_snapshot_picker_selection(const MingaChromeSnapshot *snapshot, uint32_t *out_generation, uint32_t *out_selected_item_id);
bool minga_chrome_snapshot_same_picker_selection(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** One styled segment of a picker preview line (`gui_picker_preview`, 0x7D). `flags` bit 0 is bold. */
typedef struct MingaPreviewSegment {
    uint32_t fg;
    uint8_t flags;
    MingaBytes text;
} MingaPreviewSegment;

/** Writes how many lines the shown preview has. Returns false when the preview is hidden. */
bool minga_chrome_snapshot_picker_preview(const MingaChromeSnapshot *snapshot, size_t *out_line_count);
/** How many segments preview line `line` has; 0 when there is no such line. */
size_t minga_chrome_snapshot_picker_preview_segment_count(const MingaChromeSnapshot *snapshot, size_t line);
bool minga_chrome_snapshot_picker_preview_segment(const MingaChromeSnapshot *snapshot, size_t line, size_t segment, MingaPreviewSegment *out);
bool minga_chrome_snapshot_same_picker_preview(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/**
 * The committed status bar (`gui_status_bar`, 0x76). A section the BEAM did not send reads as zero and empty, except where a `has_*` flag says whether it was sent.
 * `agent_session` is true for the agent chat variant of section 0x09, which alone carries `model_name`, `message_count` and `session_status`.
 * The modeline (0x0B, format 3 or 4) has `left_segment_count` then `right_segment_count` segments, read with `minga_chrome_snapshot_status_bar_segment`.
 * Every `MingaBytes` borrows from the snapshot until `minga_chrome_snapshot_free`.
 */
typedef struct MingaStatusBar {
    uint8_t content_kind;
    uint8_t mode;
    uint8_t flags;
    uint32_t cursor_line;
    uint32_t cursor_col;
    uint32_t line_count;
    uint16_t error_count;
    uint16_t warning_count;
    uint16_t info_count;
    uint16_t hint_count;
    uint8_t lsp_status;
    uint8_t parser_status;
    MingaBytes git_branch;
    uint16_t git_added;
    uint16_t git_modified;
    uint16_t git_deleted;
    MingaBytes file_icon;
    uint32_t file_icon_color;
    MingaBytes filename;
    MingaBytes filetype;
    MingaBytes message;
    size_t message_action_count;
    uint8_t macro_register;
    bool has_agent;
    bool agent_session;
    MingaBytes model_name;
    uint32_t message_count;
    uint8_t session_status;
    uint8_t agent_status;
    uint16_t background_count;
    MingaBytes background_label;
    MingaBytes active_tool_name;
    bool has_indent;
    uint8_t indent_type;
    uint8_t indent_size;
    bool has_modeline;
    uint8_t modeline_format;
    size_t left_segment_count;
    size_t right_segment_count;
    uint8_t selection_mode;
    uint32_t selection_size;
    MingaBytes pending_keys;
    bool has_review;
    MingaBytes review_path;
    uint8_t review_freshness;
    uint32_t review_generation;
    MingaBytes review_item_id;
    bool has_review_conflict;
    uint32_t review_conflict_index;
    bool has_review_conflict_keys;
    MingaBytes keep_mine_key;
    MingaBytes use_agent_key;
    bool has_needs_you;
    uint16_t needs_you_count;
} MingaStatusBar;

/** One modeline segment. `fg` and `bg` are 24-bit RGB; `flags` bit 0 says it has a compact form; `icon` and `detail` are empty in format 3. */
typedef struct MingaModelineSegment {
    MingaBytes name;
    uint32_t fg;
    uint32_t bg;
    uint8_t attrs;
    MingaBytes text;
    MingaBytes target;
    uint8_t drop;
    uint8_t flags;
    uint8_t state;
    MingaBytes compact;
    MingaBytes key;
    MingaBytes label;
    MingaBytes icon;
    MingaBytes detail;
} MingaModelineSegment;

/** Writes the committed status bar. Returns false when no frame since the last keyframe sent one. */
bool minga_chrome_snapshot_status_bar(const MingaChromeSnapshot *snapshot, MingaStatusBar *out);
/** Writes modeline segment `index` of the right cluster when `right`, else of the left one. Returns false when there is no such segment. */
bool minga_chrome_snapshot_status_bar_segment(const MingaChromeSnapshot *snapshot, bool right, size_t index, MingaModelineSegment *out);
/** Writes the echo-line notice's next step `index` (section 0x13). Returns false when there is no such step. */
bool minga_chrome_snapshot_status_bar_message_action(const MingaChromeSnapshot *snapshot, size_t index, MingaEmptyListAction *out);
/** Whether both hold the very status bar one frame sent; a later frame that sends it again, even unchanged, holds a new one. NULL `previous` is the empty chrome. */
bool minga_chrome_snapshot_same_status_bar(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/* --- Chrome snapshots: agent-workflow surfaces ---
 *
 * The tasks drawer (0xAC), task review (0xB3), the agent queue (0xAD), agent help (0xAB) and the surface layout (0xA4), each with a
 * header accessor, indexed child accessors and a `same_*` check, as for the keyboard overlays. A header accessor returns false while
 * its surface is hidden. Every `MingaBytes` borrows from the snapshot until `minga_chrome_snapshot_free`.
 */

/** The open tasks drawer. `focused` is the wire byte; `view` is 0 the list, 1 a request's diff, 2 a task's output. */
typedef struct MingaTasksDrawer {
    uint8_t focused;
    MingaBytes name;
    MingaBytes title;
    MingaBytes note;
    size_t count_count;
    size_t hint_count;
    size_t row_count;
    uint8_t view;
    MingaBytes view_title;
    size_t view_line_count;
    uint16_t view_offset;
    MingaBytes prompt;
    bool has_empty;
    uint64_t key_offer;
} MingaTasksDrawer;

/** How many tasks are in one state; `state` is the design-token state byte. */
typedef struct MingaTasksDrawerCount {
    uint8_t state;
    uint16_t count;
} MingaTasksDrawerCount;

typedef struct MingaTasksDrawerHint {
    MingaBytes key;
    MingaBytes label;
} MingaTasksDrawerHint;

/** One task or subagent row. `flags` bit 0 is the last child, bit 1 the selection. */
typedef struct MingaTasksDrawerRow {
    MingaBytes id;
    uint8_t depth;
    uint8_t flags;
    uint8_t state;
    MingaBytes title;
    MingaBytes words;
    MingaBytes age;
    size_t detail_count;
    size_t action_count;
    uint64_t approval_offer;
} MingaTasksDrawerRow;

/** One detail or view line, with its number in the file a diff changes (0 for none). */
typedef struct MingaTasksDrawerLine {
    MingaBytes text;
    uint32_t number;
} MingaTasksDrawerLine;

bool minga_chrome_snapshot_tasks_drawer(const MingaChromeSnapshot *snapshot, MingaTasksDrawer *out);
bool minga_chrome_snapshot_tasks_drawer_count(const MingaChromeSnapshot *snapshot, size_t index, MingaTasksDrawerCount *out);
bool minga_chrome_snapshot_tasks_drawer_hint(const MingaChromeSnapshot *snapshot, size_t index, MingaTasksDrawerHint *out);
bool minga_chrome_snapshot_tasks_drawer_row(const MingaChromeSnapshot *snapshot, size_t index, MingaTasksDrawerRow *out);
bool minga_chrome_snapshot_tasks_drawer_row_detail(const MingaChromeSnapshot *snapshot, size_t row, size_t index, MingaTasksDrawerLine *out);
bool minga_chrome_snapshot_tasks_drawer_row_action(const MingaChromeSnapshot *snapshot, size_t row, size_t index, MingaTasksDrawerHint *out);
bool minga_chrome_snapshot_tasks_drawer_view_line(const MingaChromeSnapshot *snapshot, size_t index, MingaTasksDrawerLine *out);
/** Writes the drawer's empty state. Returns false when the drawer is hidden or has none. */
bool minga_chrome_snapshot_tasks_drawer_empty(const MingaChromeSnapshot *snapshot, MingaEmptyList *out);
bool minga_chrome_snapshot_tasks_drawer_empty_action(const MingaChromeSnapshot *snapshot, size_t index, MingaEmptyListAction *out);
bool minga_chrome_snapshot_same_tasks_drawer(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** The open agent queue. `focused` is the wire byte; `selected_id` is 0 for no selection. */
typedef struct MingaAgentQueue {
    uint8_t focused;
    uint32_t workspace_id;
    MingaBytes record_id;
    MingaBytes title;
    MingaBytes summary;
    MingaBytes removed_note;
    uint64_t selected_id;
    size_t hint_count;
    size_t pending_count;
    size_t removed_count;
} MingaAgentQueue;

/** A key the queue offers; `action` is its `agent_queue_action` wire byte. */
typedef struct MingaAgentQueueHint {
    uint8_t action;
    MingaBytes key;
    MingaBytes label;
} MingaAgentQueueHint;

/** One queued message. `kind` is 0 steering, 1 follow-up; `send_now` is the wire byte. */
typedef struct MingaAgentQueueRow {
    uint64_t id;
    uint64_t revision;
    uint8_t kind;
    MingaBytes label;
    MingaBytes preview;
    uint16_t attachment_count;
    uint16_t more_lines;
    uint8_t send_now;
    size_t attachment_label_count;
} MingaAgentQueueRow;

bool minga_chrome_snapshot_agent_queue(const MingaChromeSnapshot *snapshot, MingaAgentQueue *out);
bool minga_chrome_snapshot_agent_queue_hint(const MingaChromeSnapshot *snapshot, size_t index, MingaAgentQueueHint *out);
/** Writes row `index` of the removed rows when `removed`, else of the pending ones. */
bool minga_chrome_snapshot_agent_queue_row(const MingaChromeSnapshot *snapshot, bool removed, size_t index, MingaAgentQueueRow *out);
bool minga_chrome_snapshot_agent_queue_row_attachment(const MingaChromeSnapshot *snapshot, bool removed, size_t row, size_t index, MingaBytes *out);
/** Writes the open queue's empty state, which is empty when the queue has messages. */
bool minga_chrome_snapshot_agent_queue_empty(const MingaChromeSnapshot *snapshot, MingaEmptyList *out);
bool minga_chrome_snapshot_agent_queue_empty_action(const MingaChromeSnapshot *snapshot, size_t index, MingaEmptyListAction *out);
bool minga_chrome_snapshot_same_agent_queue(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

typedef struct MingaAgentHelpGroup {
    MingaBytes title;
    size_t binding_count;
} MingaAgentHelpGroup;

typedef struct MingaAgentHelpBinding {
    MingaBytes key;
    MingaBytes description;
} MingaAgentHelpBinding;

/** Writes how many groups the shown agent help has. Returns false while it is hidden. */
bool minga_chrome_snapshot_agent_help(const MingaChromeSnapshot *snapshot, size_t *out_group_count);
bool minga_chrome_snapshot_agent_help_group(const MingaChromeSnapshot *snapshot, size_t index, MingaAgentHelpGroup *out);
bool minga_chrome_snapshot_agent_help_binding(const MingaChromeSnapshot *snapshot, size_t group, size_t index, MingaAgentHelpBinding *out);
bool minga_chrome_snapshot_same_agent_help(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** Where one surface sits, in cells. */
typedef struct MingaSurfacePlacement {
    uint16_t surface_id;
    uint16_t row;
    uint16_t col;
    uint16_t width;
    uint16_t height;
    uint16_t z;
    uint8_t hit_kind;
} MingaSurfacePlacement;

/** Writes how many placements the committed surface layout has (0 without a placements section). Returns false when no frame since the last keyframe sent one. */
bool minga_chrome_snapshot_surface_layout(const MingaChromeSnapshot *snapshot, size_t *out_placement_count);
bool minga_chrome_snapshot_surface_layout_placement(const MingaChromeSnapshot *snapshot, size_t index, MingaSurfacePlacement *out);
bool minga_chrome_snapshot_same_surface_layout(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** The open task review. `selected_line` is UINT32_MAX for no selection; metadata merged since the nodes' command is included. */
typedef struct MingaTaskReview {
    uint16_t window_id;
    uint64_t generation;
    uint64_t offer;
    uint32_t selected_line;
    size_t closed_group_count;
    size_t node_count;
} MingaTaskReview;

/** One review node. `kind` is its wire byte; `flags` bit 0 says it expands, bit 1 that it is a new file. */
typedef struct MingaTaskReviewNode {
    MingaBytes id;
    MingaBytes parent_id;
    uint8_t kind;
    uint32_t line;
    uint8_t flags;
    size_t field_count;
} MingaTaskReviewNode;

/** One field of a review node over UTF-8 bytes `first_byte..last_byte` of its line. `role` is its wire byte. */
typedef struct MingaTaskReviewField {
    uint8_t role;
    uint8_t state;
    uint8_t action;
    uint32_t first_byte;
    uint32_t last_byte;
    MingaBytes text;
} MingaTaskReviewField;

bool minga_chrome_snapshot_task_review(const MingaChromeSnapshot *snapshot, MingaTaskReview *out);
bool minga_chrome_snapshot_task_review_closed_group(const MingaChromeSnapshot *snapshot, size_t index, uint32_t *out_line);
bool minga_chrome_snapshot_task_review_node(const MingaChromeSnapshot *snapshot, size_t index, MingaTaskReviewNode *out);
bool minga_chrome_snapshot_task_review_field(const MingaChromeSnapshot *snapshot, size_t node, size_t index, MingaTaskReviewField *out);
/** Whether both hold the very task review command one frame sent, its metadata included. */
bool minga_chrome_snapshot_same_task_review(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
/** Whether both hold the nodes of the very same `gui_task_review` command; a metadata update merged onto them since does not count. */
bool minga_chrome_snapshot_same_task_review_nodes(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** Sources of styled documentation lines for `minga_chrome_snapshot_rich_line`. */
#define MINGA_RICH_LINES_COMPLETION 1
#define MINGA_RICH_LINES_COMPLETION_SELECTION 2

/** The open completion. `selected_item_id` is the command's, replaced by a selection merged since; its merged documentation is read from `MINGA_RICH_LINES_COMPLETION`. */
typedef struct MingaCompletion {
    uint16_t anchor_row;
    uint16_t anchor_col;
    uint16_t selected_offset;
    MingaBytes selected_item_id;
    uint32_t total_count;
    uint32_t matched_count;
    uint8_t incomplete;
    uint32_t generation;
    size_t item_count;
    size_t documentation_line_count;
} MingaCompletion;

/** One completion item; `kind` is its `completion_kind` wire byte. */
typedef struct MingaCompletionItem {
    uint8_t kind;
    MingaBytes label;
    MingaBytes detail;
    MingaBytes id;
    MingaBytes source;
    size_t match_range_count;
} MingaCompletionItem;

typedef struct MingaCompletionMatchRange {
    uint16_t start;
    uint16_t length;
} MingaCompletionMatchRange;

/** The `gui_completion_selection` sent since the last completion command, as sent; its documentation is read from `MINGA_RICH_LINES_COMPLETION_SELECTION`. */
typedef struct MingaCompletionSelection {
    uint32_t generation;
    MingaBytes selected_item_id;
    size_t documentation_line_count;
} MingaCompletionSelection;

/** One styled documentation line; `line_type` is its wire byte. */
typedef struct MingaRichLine {
    uint8_t line_type;
    size_t segment_count;
} MingaRichLine;

/** One styled run. `rgb` and `flags` (bit 0 bold, 1 italic, 2 underline) are set for style 13, `link_id` for styles 14 and 15. */
typedef struct MingaRichSegment {
    uint8_t style;
    uint32_t rgb;
    uint8_t flags;
    uint16_t link_id;
    MingaBytes text;
} MingaRichSegment;

bool minga_chrome_snapshot_completion(const MingaChromeSnapshot *snapshot, MingaCompletion *out);
bool minga_chrome_snapshot_completion_item(const MingaChromeSnapshot *snapshot, size_t index, MingaCompletionItem *out);
bool minga_chrome_snapshot_completion_item_match_range(const MingaChromeSnapshot *snapshot, size_t item, size_t index, MingaCompletionMatchRange *out);
/** Whether both hold the completion of the very same `gui_completion` command; a selection merged into it since does not count. */
bool minga_chrome_snapshot_same_completion(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
bool minga_chrome_snapshot_completion_selection(const MingaChromeSnapshot *snapshot, MingaCompletionSelection *out);
bool minga_chrome_snapshot_same_completion_selection(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
bool minga_chrome_snapshot_rich_line(const MingaChromeSnapshot *snapshot, uint8_t source, size_t index, MingaRichLine *out);
bool minga_chrome_snapshot_rich_segment(const MingaChromeSnapshot *snapshot, uint8_t source, size_t line, size_t index, MingaRichSegment *out);

/** The last file tree command, hidden or not. `tree_flags` and `tree_state` are the wire bytes; `selected_id` and `focused` are the command's, replaced by a selection merged since. */
typedef struct MingaFileTree {
    uint8_t tree_flags;
    uint8_t tree_state;
    uint32_t generation;
    MingaBytes selected_id;
    bool focused;
    MingaBytes root;
    uint16_t tree_width;
    MingaBytes error_reason;
    size_t row_count;
    bool has_empty;
} MingaFileTree;

/** One file tree row. `row_flags`, `git_status` and `editing_type` are the wire bytes; `guides` holds one byte per ancestor level, nonzero where a guide line continues. */
typedef struct MingaFileTreeRow {
    uint32_t path_hash;
    uint16_t row_flags;
    uint8_t depth;
    uint8_t git_status;
    uint16_t diagnostic_error_count;
    uint16_t diagnostic_warning_count;
    uint16_t diagnostic_info_count;
    uint16_t diagnostic_hint_count;
    const uint8_t *guides;
    size_t guide_count;
    MingaBytes id;
    MingaBytes path;
    MingaBytes rel_path;
    MingaBytes name;
    MingaBytes icon;
    uint8_t editing_type;
    uint32_t editing_token;
    MingaBytes editing_text;
    uint32_t icon_color;
    uint8_t heat_level;
} MingaFileTreeRow;

/** The `gui_file_tree_selection` sent since the last file tree command, as sent. */
typedef struct MingaFileTreeSelection {
    bool focused;
    uint32_t generation;
    MingaBytes selected_id;
} MingaFileTreeSelection;

bool minga_chrome_snapshot_file_tree(const MingaChromeSnapshot *snapshot, MingaFileTree *out);
bool minga_chrome_snapshot_file_tree_row(const MingaChromeSnapshot *snapshot, size_t index, MingaFileTreeRow *out);
bool minga_chrome_snapshot_file_tree_empty(const MingaChromeSnapshot *snapshot, MingaEmptyList *out);
bool minga_chrome_snapshot_file_tree_empty_action(const MingaChromeSnapshot *snapshot, size_t index, MingaEmptyListAction *out);
bool minga_chrome_snapshot_file_tree_close_hint(const MingaChromeSnapshot *snapshot, MingaEmptyListAction *out);
/** Whether both hold the tree of the very same `gui_file_tree` command; a selection merged into it since does not count. */
bool minga_chrome_snapshot_same_file_tree(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
bool minga_chrome_snapshot_file_tree_selection(const MingaChromeSnapshot *snapshot, MingaFileTreeSelection *out);
bool minga_chrome_snapshot_same_file_tree_selection(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** The last structured list command that landed for one `surface_id`; offer 0 is hidden. `focused`, `placement`, `surface_id`, `status`, and `flags` are the wire bytes. */
typedef struct MingaStructuredList {
    uint8_t surface_id;
    uint64_t instance_id;
    uint8_t placement;
    uint64_t offer;
    uint8_t focused;
    uint8_t flags;
    uint8_t status;
    MingaBytes status_label;
    uint8_t height_percent;
    uint64_t selected_id;
    uint64_t current_id;
    uint64_t marked_id;
    uint64_t anchor_id;
    uint32_t resume_generation;
    uint32_t scroll_sequence;
    MingaBytes title;
    MingaBytes subtitle;
    MingaBytes footer_caption;
    size_t hint_count;
    size_t control_count;
    uint8_t has_banner;
    uint64_t first_retained_id;
    size_t row_count;
    uint64_t filter_offer;
} MingaStructuredList;

/** One header hint of a structured list surface. Empty `action_id` means passive display hint. */
typedef struct MingaStructuredListHint {
    MingaBytes key;
    MingaBytes label;
    MingaBytes action_id;
    MingaBytes accessibility_label;
} MingaStructuredListHint;

/** One interactive control of a structured list surface. */
typedef struct MingaStructuredListControl {
    uint8_t kind;
    MingaBytes key;
    MingaBytes label;
    MingaBytes value;
    MingaBytes action_id;
    MingaBytes accessibility_label;
    uint8_t tone;
    uint8_t flags;
} MingaStructuredListControl;

/** Optional inline banner of a structured list surface (`id == 0` means absent). */
typedef struct MingaStructuredListBanner {
    uint64_t id;
    uint8_t tone;
    MingaBytes message;
    MingaBytes action_id;
    MingaBytes action_label;
} MingaStructuredListBanner;

/** One row of a structured list surface, in strictly ascending non-zero id order. */
typedef struct MingaStructuredListRow {
    uint64_t id;
    uint64_t parent_id;
    uint8_t depth;
    uint8_t glyph;
    uint8_t tone;
    uint8_t flags;
    MingaBytes icon;
    MingaBytes title;
    MingaBytes subtitle;
    MingaBytes badge;
    MingaBytes meta;
    size_t sample_count;
    size_t action_count;
} MingaStructuredListRow;

size_t minga_chrome_snapshot_structured_list_count(const MingaChromeSnapshot *snapshot, uint8_t surface_id);
bool minga_chrome_snapshot_structured_list_at(const MingaChromeSnapshot *snapshot, uint8_t surface_id, size_t index, MingaStructuredList *out);
bool minga_chrome_snapshot_structured_list_instance(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t instance_id, MingaStructuredList *out);
bool minga_chrome_snapshot_structured_list(const MingaChromeSnapshot *snapshot, uint8_t surface_id, MingaStructuredList *out);
bool minga_chrome_snapshot_structured_list_instance_hint(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t instance_id, size_t index, MingaStructuredListHint *out);
bool minga_chrome_snapshot_structured_list_hint(const MingaChromeSnapshot *snapshot, uint8_t surface_id, size_t index, MingaStructuredListHint *out);
bool minga_chrome_snapshot_structured_list_instance_control(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t instance_id, size_t index, MingaStructuredListControl *out);
bool minga_chrome_snapshot_structured_list_control(const MingaChromeSnapshot *snapshot, uint8_t surface_id, size_t index, MingaStructuredListControl *out);
bool minga_chrome_snapshot_structured_list_instance_banner(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t instance_id, MingaStructuredListBanner *out);
bool minga_chrome_snapshot_structured_list_banner(const MingaChromeSnapshot *snapshot, uint8_t surface_id, MingaStructuredListBanner *out);
bool minga_chrome_snapshot_structured_list_instance_row_id(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t instance_id, size_t index, uint64_t *out);
bool minga_chrome_snapshot_structured_list_row_id(const MingaChromeSnapshot *snapshot, uint8_t surface_id, size_t index, uint64_t *out);
bool minga_chrome_snapshot_structured_list_instance_row(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t instance_id, size_t index, MingaStructuredListRow *out);
bool minga_chrome_snapshot_structured_list_row(const MingaChromeSnapshot *snapshot, uint8_t surface_id, size_t index, MingaStructuredListRow *out);
bool minga_chrome_snapshot_structured_list_instance_row_sample(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t instance_id, size_t row_index, size_t sample_index, uint16_t *out);
bool minga_chrome_snapshot_structured_list_instance_row_action(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t instance_id, size_t row_index, size_t action_index, MingaStructuredListControl *out);
bool minga_chrome_snapshot_structured_list_empty(const MingaChromeSnapshot *snapshot, uint8_t surface_id, MingaEmptyList *out);
bool minga_chrome_snapshot_structured_list_empty_action(const MingaChromeSnapshot *snapshot, uint8_t surface_id, size_t index, MingaEmptyListAction *out);
bool minga_chrome_snapshot_same_structured_list_instance(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous, uint8_t surface_id, uint64_t instance_id);
bool minga_chrome_snapshot_same_structured_list(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous, uint8_t surface_id);
bool minga_chrome_snapshot_same_structured_lists(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous, uint8_t surface_id);
bool minga_chrome_snapshot_same_structured_list_instance_rows(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous, uint8_t surface_id, uint64_t instance_id);
/** Whether both hold the very structured list rows one replacement sent for `surface_id`; a metadata update since keeps them. */
bool minga_chrome_snapshot_same_structured_list_rows(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous, uint8_t surface_id);
bool minga_chrome_snapshot_same_structured_list_instance_row_generation(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous, uint8_t surface_id, uint64_t instance_id);
/** Whether both derive from the same replacement for `surface_id`, including after an append or prune. */
bool minga_chrome_snapshot_same_structured_list_row_generation(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous, uint8_t surface_id);

/** Header of one committed visible popover card surface (`gui_popover_card`, 0xBC). Enum fields carry wire bytes. */
typedef struct MingaPopoverCard {
    uint8_t surface_id;
    uint64_t card_id;
    uint64_t offer;
    uint8_t placement;
    uint8_t size_hint;
    uint8_t extent_kind;
    uint16_t extent_value;
    uint16_t anchor_row;
    uint16_t anchor_col;
    uint8_t focused;
    uint8_t flags;
    uint16_t scroll_offset;
    MingaBytes title;
    MingaBytes subtitle;
    MingaBytes badge;
    uint8_t chrome_anchor;
    size_t action_count;
    size_t block_count;
} MingaPopoverCard;

/** One action offered by a popover card. */
typedef struct MingaPopoverAction {
    MingaBytes action_id;
    MingaBytes label;
    MingaBytes key;
    MingaBytes accessibility_label;
    uint8_t tone;
    /** A declaration can carry zero payload bytes. */
    bool has_payload;
    uint64_t payload_row_id;
    uint64_t payload_aux_id;
    MingaBytes payload;
} MingaPopoverAction;

/** One content block inside a popover card body. */
typedef struct MingaPopoverBlock {
    uint8_t kind;
    uint8_t tone;
    uint8_t flags;
    uint8_t level;
    uint16_t value;
    uint64_t id;
    MingaBytes label;
    MingaBytes text;
    size_t span_count;
    size_t cell_count;
} MingaPopoverBlock;

/** One styled inline span inside a popover block. */
typedef struct MingaPopoverSpan {
    uint8_t tone;
    uint8_t flags;
    uint64_t link_id;
    MingaBytes text;
} MingaPopoverSpan;

size_t minga_chrome_snapshot_popover_card_count(const MingaChromeSnapshot *snapshot, uint8_t surface_id);
bool minga_chrome_snapshot_popover_card_at(const MingaChromeSnapshot *snapshot, uint8_t surface_id, size_t index, MingaPopoverCard *out);
bool minga_chrome_snapshot_popover_card(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t card_id, MingaPopoverCard *out);
bool minga_chrome_snapshot_popover_card_action(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t card_id, size_t index, MingaPopoverAction *out);
bool minga_chrome_snapshot_popover_card_block(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t card_id, size_t index, MingaPopoverBlock *out);
bool minga_chrome_snapshot_popover_card_span(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t card_id, size_t block_index, size_t index, MingaPopoverSpan *out);
bool minga_chrome_snapshot_popover_card_cell(const MingaChromeSnapshot *snapshot, uint8_t surface_id, uint64_t card_id, size_t block_index, size_t index, MingaBytes *out);
bool minga_chrome_snapshot_same_popover_card(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous, uint8_t surface_id, uint64_t card_id);
bool minga_chrome_snapshot_same_popover_cards(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous, uint8_t surface_id);

/* --- Shell chrome: notifications (0x99), edit timeline (0x9B), empty state (0xA5), config state (0x97), menu bar (0xAD) and the committed theme (0x74) ---
 * Each command replaces its surface. Notifications, the edit timeline and the empty state clear on a keyframe; config state and the menu bar are settings a keyframe keeps. The theme is the committed model's own. Strings are the bytes the BEAM sent, unchecked; every pointer borrows from the snapshot.
 */

/** The last notification list since the last keyframe: its payload version and card count. */
typedef struct MingaNotifications {
    uint8_t version;
    size_t count;
} MingaNotifications;

/** One notification card. `level` is the wire byte (0 info to 4 progress); `auto_dismiss_ms` is UINT32_MAX for a card that stays. */
typedef struct MingaNotification {
    MingaBytes id;
    uint8_t level;
    uint8_t flags;
    uint64_t created_at;
    uint64_t updated_at;
    uint32_t auto_dismiss_ms;
    MingaBytes title;
    MingaBytes body;
    MingaBytes source;
    uint16_t repeat_count;
    size_t action_count;
} MingaNotification;

/** One action on a notification card. */
typedef struct MingaNotificationAction {
    MingaBytes id;
    MingaBytes label;
    MingaBytes key;
} MingaNotificationAction;

/** The visible project home. */
typedef struct MingaEmptyState {
    uint8_t version;
    uint8_t place;
    MingaBytes title;
    MingaBytes path;
    MingaBytes project_icon;
    MingaBytes git_branch;
    uint32_t git_changed_count;
    MingaBytes last_commit_age;
    MingaBytes folder_note;
    uint16_t needs_you_count;
    uint16_t working_count;
    MingaBytes review_label;
    MingaBytes review_shortcut;
    MingaBytes status;
    MingaBytes note;
    MingaBytes focused_id;
    uint8_t composer_focused;
    MingaBytes composer_text;
    uint64_t composer_image_offer;
    size_t composer_image_count;
    MingaBytes composer_target_label;
    uint8_t composer_is_scratch;
    MingaBytes composer_placeholder;
    MingaBytes composer_focus_hint;
    MingaBytes model_label;
    MingaBytes thinking_label;
    uint8_t provider_status;
    MingaBytes installing_label;
    size_t section_count;
} MingaEmptyState;

/** One image attached to Home. The name is borrowed from the snapshot. */
typedef struct MingaHomeImage {
    uint64_t id;
    MingaBytes name;
} MingaHomeImage;

/** One project home section; `section_id` is the wire byte. */
typedef struct MingaEmptyStateSection {
    uint8_t section_id;
    MingaBytes title;
    MingaBytes empty;
    uint16_t active_count;
    size_t item_count;
} MingaEmptyStateSection;

/** One project home row; `kind` is the wire byte and `icon_color` 0xRRGGBB. */
typedef struct MingaEmptyStateItem {
    uint8_t kind;
    MingaBytes id;
    MingaBytes label;
    MingaBytes detail;
    MingaBytes meta;
    MingaBytes jump_key;
    MingaBytes chord;
    MingaBytes icon;
    uint32_t icon_color;
    uint8_t icon_kind;
    MingaBytes state;
    uint8_t state_code;
    uint8_t group;
    uint8_t flags;
    uint16_t needs_you_count;
    uint16_t working_count;
    MingaBytes branch;
    uint32_t changed_count;
    uint16_t open_files_count;
    MingaBytes git_status;
    MingaBytes line_hint;
    MingaBytes dir_path;
    MingaBytes filename;
    uint16_t error_count;
    MingaBytes recency_label;
    MingaBytes target_label;
    MingaBytes snippet;
} MingaEmptyStateItem;

/** The window-level New project modal (`gui_new_project_modal`, 0xBD). */
typedef struct MingaNewProjectModal {
    uint8_t visible;
    uint8_t is_existing_git;
    uint8_t submitting;
    uint8_t can_submit;
    MingaBytes title;
    MingaBytes path_text;
    MingaBytes resolved_path;
    MingaBytes error;
    MingaBytes status_text;
    MingaBytes create_hint;
    MingaBytes submit_label;
    MingaBytes submit_key;
    MingaBytes cancel_label;
    MingaBytes cancel_key;
    size_t step_count;
} MingaNewProjectModal;

/** One step in `gui_onboarding` (0xBE). */
typedef struct MingaOnboardingStep {
    MingaBytes id;
    MingaBytes label;
    MingaBytes subtitle;
    uint8_t completed;
} MingaOnboardingStep;

/** A key hint pill on an editing-model option card. */
typedef struct MingaOnboardingKeyHint {
    MingaBytes key;
    MingaBytes label;
    uint8_t tone;
} MingaOnboardingKeyHint;

/** An editing-model option card in Step 1 (`Keys`). */
typedef struct MingaOnboardingEditingModelOption {
    uint8_t id;
    MingaBytes title;
    MingaBytes badge;
    MingaBytes description;
    uint8_t selected;
    size_t hint_count;
} MingaOnboardingEditingModelOption;

/** A live workflow preview row in Step 1 (`Keys`). */
typedef struct MingaOnboardingPreviewRow {
    MingaBytes description;
    MingaBytes key;
} MingaOnboardingPreviewRow;

/** A palette preview row in Step 1 (`Keys`). */
typedef struct MingaOnboardingPaletteItem {
    MingaBytes label;
    MingaBytes key;
    uint8_t muted;
} MingaOnboardingPaletteItem;

/** A theme card option in Step 2 (`Appearance`). */
typedef struct MingaOnboardingThemeOption {
    MingaBytes id;
    MingaBytes label;
    MingaBytes description;
    uint8_t selected;
} MingaOnboardingThemeOption;

/** A monospace font option in Step 2 (`Appearance`). */
typedef struct MingaOnboardingFontOption {
    MingaBytes name;
    uint8_t bundled;
    uint8_t installed;
    uint8_t selected;
} MingaOnboardingFontOption;

/** A syntax-toned token inside a preview line. */
typedef struct MingaOnboardingToken {
    MingaBytes text;
    uint8_t tone;
} MingaOnboardingToken;

/** A line in the config preview or Step 2 sample code preview. */
typedef struct MingaOnboardingConfigPreviewLine {
    uint16_t line_number;
    uint8_t is_active_step;
    uint8_t twist_kind;
    size_t token_count;
} MingaOnboardingConfigPreviewLine;

/** Header fields of `gui_onboarding` (0xBE). */
typedef struct MingaOnboardingHeader {
    MingaBytes header_subtitle;
    MingaBytes config_path_display;
    MingaBytes save_error;
    MingaBytes status_label;
} MingaOnboardingHeader;

/** Step 1 (`Keys`) section fields of `gui_onboarding` (0xBE). */
typedef struct MingaOnboardingKeysSection {
    uint8_t editing_model;
    size_t option_count;
    MingaBytes preview_title;
    MingaBytes preview_badge;
    size_t preview_row_count;
    MingaBytes palette_title;
    MingaBytes palette_crumb;
    size_t palette_item_count;
} MingaOnboardingKeysSection;

/** Step 2 (`Appearance`) section fields of `gui_onboarding` (0xBE). */
typedef struct MingaOnboardingAppearanceSection {
    MingaBytes theme;
    size_t theme_option_count;
    MingaBytes font_family;
    size_t font_option_count;
    uint8_t custom_font_selected;
    MingaBytes custom_font_text;
    uint8_t custom_font_focused;
    uint8_t custom_font_status;
    MingaBytes custom_font_status_text;
    uint8_t font_size;
    uint8_t font_ligatures;
    MingaBytes font_zoom_hint;
    MingaBytes ligature_sample;
    size_t sample_line_count;
} MingaOnboardingAppearanceSection;

/** Footer and navigation chrome fields of `gui_onboarding` (0xBE). */
typedef struct MingaOnboardingNav {
    uint8_t can_back;
    uint8_t can_next;
    MingaBytes next_label;
    MingaBytes next_key;
    MingaBytes back_label;
    MingaBytes back_key;
    MingaBytes skip_label;
    MingaBytes skip_key;
    MingaBytes footer_move_key;
    MingaBytes footer_move_label;
    MingaBytes footer_next_key;
    MingaBytes footer_next_label;
} MingaOnboardingNav;

/** One curated AI plugin row on Step 3 (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingAiPlugin {
    MingaBytes id;
    MingaBytes name;
    MingaBytes description;
    MingaBytes cli_name;
    uint8_t cli_status;
    MingaBytes cli_status_text;
    MingaBytes install_guidance;
    uint8_t selected;
    MingaBytes restart_hint;
} MingaOnboardingAiPlugin;

/** Apple Intelligence default-model state on Step 3 (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingAppleIntelligence {
    uint8_t visible;
    uint8_t status;
    MingaBytes reason;
    uint8_t selected;
    uint8_t can_toggle;
    MingaBytes source_label;
    MingaBytes label;
} MingaOnboardingAppleIntelligence;

/** ChatGPT OAuth status on Step 3 (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingOAuthState {
    uint8_t status;
    MingaBytes error;
    MingaBytes status_label;
    MingaBytes action_label;
} MingaOnboardingOAuthState;

/** One Direct API key provider option on Step 3 (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingApiKeyProvider {
    MingaBytes id;
    MingaBytes label;
    MingaBytes placeholder;
} MingaOnboardingApiKeyProvider;

/** One BEAM-masked saved Direct API key chip on Step 3 (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingSavedApiKey {
    MingaBytes provider_id;
    MingaBytes provider_label;
    MingaBytes masked_value;
} MingaOnboardingSavedApiKey;

/** One discovered or manual model entry for the new company gateway draft (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingGatewayModel {
    MingaBytes id;
    uint8_t selected;
    uint8_t tools;
    uint32_t context_window;
    uint32_t max_output;
} MingaOnboardingGatewayModel;

/** Company gateway state and new-gateway draft (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingGateway {
    uint8_t expanded;
    uint8_t has_existing;
    MingaBytes existing_guidance;
    MingaBytes name;
    MingaBytes base_url;
    uint8_t has_token;
    uint8_t verify_status;
    MingaBytes verify_error;
    MingaBytes validation_error;
    size_t discovered_model_count;
    size_t manual_model_count;
    uint8_t can_verify;
    uint8_t has_draft;
} MingaOnboardingGateway;

/** Step 3 (AI and models) section of `gui_onboarding` (0xBE). */
typedef struct MingaOnboardingAiSection {
    size_t plugin_count;
    MingaOnboardingAppleIntelligence apple_intelligence;
    MingaOnboardingOAuthState oauth;
    size_t api_key_provider_count;
    size_t saved_api_key_count;
    MingaOnboardingGateway gateway;
    MingaBytes credentials_note;
    MingaBytes config_preview_footnote;
} MingaOnboardingAiSection;

/** Shared Finish result carried in `gui_onboarding` (0xBE). */
typedef struct MingaOnboardingFinishResult {
    uint8_t phase;
    uint8_t apply_outcome;
    MingaBytes status_text;
    MingaBytes recovery_text;
    MingaBytes restart_summary;
    uint8_t can_retry;
    uint8_t can_open_home;
    uint8_t can_continue_to_home;
} MingaOnboardingFinishResult;

/** One MCP harness integration row on Step 4 (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingMcpHarness {
    MingaBytes id;
    MingaBytes label;
    uint8_t detected;
    uint8_t selectable;
    uint8_t selected;
    MingaBytes install_hint;
    uint8_t result;
    MingaBytes result_detail;
} MingaOnboardingMcpHarness;

/** One configured remote SSH host endpoint on Step 4 (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingRemoteHost {
    MingaBytes id;
    MingaBytes display;
    MingaBytes host;
    MingaBytes user;
    uint8_t has_port;
    uint16_t port;
} MingaOnboardingRemoteHost;

/** Step 4 (`Integrations`) section of `gui_onboarding` (0xBE). */
typedef struct MingaOnboardingIntegrationsSection {
    uint8_t mcp_mode;
    MingaBytes mcp_summary;
    size_t harness_count;
    size_t remote_host_count;
    MingaBytes remote_draft;
    uint8_t can_add_remote;
    MingaBytes remote_error;
} MingaOnboardingIntegrationsSection;

/** One optional editor extension row on Step 5 (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingExtensionOption {
    MingaBytes id;
    MingaBytes label;
    uint8_t recommended;
    uint8_t selected;
    uint8_t supports_hex;
    MingaBytes supported_sources_note;
} MingaOnboardingExtensionOption;

/** One ordered `ON FINISH` checklist row on Step 5 (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboardingFinishTask {
    MingaBytes id;
    MingaBytes label;
    uint8_t status;
    MingaBytes detail;
} MingaOnboardingFinishTask;

/** Step 5 (`Extras`) section of `gui_onboarding` (0xBE). */
typedef struct MingaOnboardingExtrasSection {
    uint8_t install_cli;
    uint8_t cli_already_installed;
    MingaBytes cli_status_note;
    uint8_t approval_mode;
    uint8_t sandbox_enabled;
    uint8_t sandbox_available;
    MingaBytes sandbox_status_note;
    MingaBytes sandbox_tooltip;
    uint8_t extension_source;
    size_t extension_count;
    size_t finish_task_count;
} MingaOnboardingExtrasSection;

/** The `Servus.` onboarding wizard (`gui_onboarding`, 0xBE). */
typedef struct MingaOnboarding {
    uint8_t visible;
    uint8_t step_index;
    size_t step_count;
    MingaOnboardingHeader header;
    MingaOnboardingKeysSection keys;
    MingaOnboardingAppearanceSection appearance;
    size_t config_preview_line_count;
    MingaOnboardingNav nav;
    MingaOnboardingAiSection ai;
    MingaOnboardingFinishResult finish;
    MingaOnboardingIntegrationsSection integrations;
    MingaOnboardingExtrasSection extras;
} MingaOnboarding;

/** The last config state's child counts. */
typedef struct MingaConfigState {
    size_t option_count;
    size_t theme_preview_count;
    size_t keybinding_count;
} MingaConfigState;

/** One option. `value_type`: 1 boolean (`bool_value`), 2 integer (`int_value`), 3 string and 4 atom (`text`), 5 float (`float_bits`). */
typedef struct MingaConfigOption {
    MingaBytes name;
    uint8_t value_type;
    bool bool_value;
    int32_t int_value;
    uint64_t float_bits;
    MingaBytes text;
} MingaConfigOption;

/** One built-in theme preview; colours are 0xRRGGBB. */
typedef struct MingaThemePreview {
    MingaBytes display_name;
    MingaBytes atom;
    uint32_t editor_bg;
    uint32_t editor_fg;
    uint32_t accent;
} MingaThemePreview;

/** One keybinding the settings panel lists. */
typedef struct MingaConfigKeybinding {
    MingaBytes mode;
    MingaBytes key;
    MingaBytes command;
    MingaBytes description;
} MingaConfigKeybinding;

/** The last menu bar's item count. */
typedef struct MingaMenuBar {
    size_t item_count;
} MingaMenuBar;

/** One menu bar item; `kind` is 0 command or 1 group. */
typedef struct MingaMenuBarItem {
    MingaBytes path;
    MingaBytes label;
    MingaBytes section;
    uint8_t kind;
    MingaBytes command;
    MingaBytes platform_key;
} MingaMenuBarItem;

/** The committed theme's slot count. */
typedef struct MingaTheme {
    size_t slot_count;
} MingaTheme;

/** One theme slot and its colour, 0xRRGGBB. */
typedef struct MingaThemeColor {
    uint8_t slot;
    uint32_t rgb;
} MingaThemeColor;

bool minga_chrome_snapshot_notifications(const MingaChromeSnapshot *snapshot, MingaNotifications *out);
bool minga_chrome_snapshot_notification(const MingaChromeSnapshot *snapshot, size_t index, MingaNotification *out);
bool minga_chrome_snapshot_notification_action(const MingaChromeSnapshot *snapshot, size_t index, size_t action, MingaNotificationAction *out);
bool minga_chrome_snapshot_same_notifications(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
/** Writes the visible project home; false while it is hidden or not sent since the last keyframe. */
bool minga_chrome_snapshot_empty_state(const MingaChromeSnapshot *snapshot, MingaEmptyState *out);
bool minga_chrome_snapshot_home_image(const MingaChromeSnapshot *snapshot, size_t index, MingaHomeImage *out);
bool minga_chrome_snapshot_empty_state_section(const MingaChromeSnapshot *snapshot, size_t index, MingaEmptyStateSection *out);
bool minga_chrome_snapshot_empty_state_item(const MingaChromeSnapshot *snapshot, size_t index, size_t item, MingaEmptyStateItem *out);
bool minga_chrome_snapshot_same_empty_state(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
/** Writes the visible New project modal; false while hidden or not sent since the last keyframe. */
bool minga_chrome_snapshot_new_project_modal(const MingaChromeSnapshot *snapshot, MingaNewProjectModal *out);
bool minga_chrome_snapshot_new_project_modal_step(const MingaChromeSnapshot *snapshot, size_t index, MingaBytes *out);
bool minga_chrome_snapshot_same_new_project_modal(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
/** Writes the visible `Servus.` onboarding wizard; false while hidden or not sent since the last keyframe. */
bool minga_chrome_snapshot_onboarding(const MingaChromeSnapshot *snapshot, MingaOnboarding *out);
bool minga_chrome_snapshot_onboarding_step(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingStep *out);
bool minga_chrome_snapshot_onboarding_model_option(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingEditingModelOption *out);
bool minga_chrome_snapshot_onboarding_model_option_hint(const MingaChromeSnapshot *snapshot, size_t option_index, size_t hint_index, MingaOnboardingKeyHint *out);
bool minga_chrome_snapshot_onboarding_preview_row(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingPreviewRow *out);
bool minga_chrome_snapshot_onboarding_palette_item(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingPaletteItem *out);
bool minga_chrome_snapshot_onboarding_theme_option(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingThemeOption *out);
bool minga_chrome_snapshot_onboarding_font_option(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingFontOption *out);
bool minga_chrome_snapshot_onboarding_sample_line(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingConfigPreviewLine *out);
bool minga_chrome_snapshot_onboarding_sample_line_token(const MingaChromeSnapshot *snapshot, size_t line_index, size_t token_index, MingaOnboardingToken *out);
bool minga_chrome_snapshot_onboarding_config_line(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingConfigPreviewLine *out);
bool minga_chrome_snapshot_onboarding_config_line_token(const MingaChromeSnapshot *snapshot, size_t line_index, size_t token_index, MingaOnboardingToken *out);
bool minga_chrome_snapshot_onboarding_ai_plugin(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingAiPlugin *out);
bool minga_chrome_snapshot_onboarding_api_key_provider(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingApiKeyProvider *out);
bool minga_chrome_snapshot_onboarding_saved_api_key(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingSavedApiKey *out);
bool minga_chrome_snapshot_onboarding_gateway_discovered_model(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingGatewayModel *out);
bool minga_chrome_snapshot_onboarding_gateway_manual_model(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingGatewayModel *out);
bool minga_chrome_snapshot_onboarding_mcp_harness(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingMcpHarness *out);
bool minga_chrome_snapshot_onboarding_remote_host(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingRemoteHost *out);
bool minga_chrome_snapshot_onboarding_extension(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingExtensionOption *out);
bool minga_chrome_snapshot_onboarding_finish_task(const MingaChromeSnapshot *snapshot, size_t index, MingaOnboardingFinishTask *out);
bool minga_chrome_snapshot_same_onboarding(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
bool minga_chrome_snapshot_config_state(const MingaChromeSnapshot *snapshot, MingaConfigState *out);
bool minga_chrome_snapshot_config_option(const MingaChromeSnapshot *snapshot, size_t index, MingaConfigOption *out);
bool minga_chrome_snapshot_config_theme_preview(const MingaChromeSnapshot *snapshot, size_t index, MingaThemePreview *out);
bool minga_chrome_snapshot_config_keybinding(const MingaChromeSnapshot *snapshot, size_t index, MingaConfigKeybinding *out);
bool minga_chrome_snapshot_same_config_state(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
bool minga_chrome_snapshot_menu_bar(const MingaChromeSnapshot *snapshot, MingaMenuBar *out);
bool minga_chrome_snapshot_menu_bar_item(const MingaChromeSnapshot *snapshot, size_t index, MingaMenuBarItem *out);
bool minga_chrome_snapshot_same_menu_bar(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);
/** Writes the committed theme; false before the first frame. */
bool minga_chrome_snapshot_theme(const MingaChromeSnapshot *snapshot, MingaTheme *out);
bool minga_chrome_snapshot_theme_color(const MingaChromeSnapshot *snapshot, size_t index, MingaThemeColor *out);
/** Whether both hold the very theme one gui_theme set; a theme sent again, even unchanged, is a new one. */
bool minga_chrome_snapshot_same_theme(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/* --- Extension overlays (0x9C) --- */

/** The last extension overlay list since the last keyframe: how many overlays it holds. */
typedef struct MingaExtensionOverlay {
    size_t count;
} MingaExtensionOverlay;

/** One extension overlay. `shape` is the wire byte (0 cursor, 1 cursor with label, 2 label, 3 indicator); `fg` is 0xRRGGBB. */
typedef struct MingaExtensionOverlayEntry {
    MingaBytes extension;
    MingaBytes overlay_id;
    uint16_t window_id;
    uint16_t row;
    uint16_t col;
    uint8_t shape;
    uint32_t fg;
    uint8_t opacity;
    MingaBytes content;
} MingaExtensionOverlayEntry;

bool minga_chrome_snapshot_extension_overlay(const MingaChromeSnapshot *snapshot, MingaExtensionOverlay *out);
bool minga_chrome_snapshot_extension_overlay_entry(const MingaChromeSnapshot *snapshot, size_t index, MingaExtensionOverlayEntry *out);
bool minga_chrome_snapshot_same_extension_overlay(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/* --- Agent conversation (gui_agent_chat 0x78) --- */

/**
 * The agent conversation one published frame left: a clone of the committed conversation, sharing the chat,
 * the transcript messages and the peek token with it, so later frames never change it. Take it with
 * `minga_core_chrome_snapshot` at the same settlement so both describe one frame. Every `MingaBytes` and
 * pointer borrows from it until `minga_conversation_snapshot_free`, even after the session is freed.
 */
typedef struct MingaConversationSnapshot MingaConversationSnapshot;

/** The committed chat. `visible` false is a hidden chat with every other field at its default. `status` is the agent status byte, `prompt_vim_mode` the mode byte, `pane_label` 0 when no label was sent, 1 unfocused, 2 focused. Every string is UTF-8. */
typedef struct MingaAgentChat {
    bool visible;
    uint8_t status;
    MingaBytes model;
    MingaBytes thinking_level;
    MingaBytes prompt;
    uint8_t prompt_line_count;
    uint16_t prompt_cursor_line;
    uint16_t prompt_cursor_col;
    uint8_t prompt_vim_mode;
    uint8_t prompt_visible_rows;
    bool input_focused;
    uint8_t draft_attachment_count;
    uint64_t draft_attachment_offer;
    uint64_t prompt_presentation;
    size_t composer_hint_count;
    MingaBytes title;
    MingaBytes pending_model_change;
    size_t thinking_option_count;
    uint8_t pane_label;
    MingaBytes model_pill;
    /** The Stop shortcut the keyboard scope advertises, as sent; empty for none. */
    MingaBytes stop_key_hint;
    /** The live conversation split's clock anchor in Unix milliseconds; zero for none (section 0x19). */
    uint64_t session_started_at_unix_ms;
    /** The active Review shortcut, as sent; empty for none (section 0x19). */
    MingaBytes reply_review_key;
    /** Stable entry id holding transcript keyboard focus; 0 for none (section 0x1B). */
    uint32_t focused_entry_id;
    /** Focused fenced code block index (-1 for whole entry or activity rail; section 0x1B). */
    int32_t focused_block_index;
    /** Entry id of the activity rail targeted by the one-shot toggle signal; 0 for none (section 0x1B). */
    uint32_t rail_toggle_entry_id;
    /** Monotonic generation of the one-shot activity rail toggle signal; 0 for none (section 0x1B). */
    uint32_t rail_toggle_gen;
    /** One-shot transcript scroll command (0 none, 1 page_down, 2 page_up, 3 bottom, 4 top; section 0x1B). */
    uint8_t scroll_cmd;
    /** Monotonic generation of the one-shot transcript scroll command; 0 for none (section 0x1B). */
    uint32_t scroll_gen;
    /** Whether an in-flight stop request for the displayed turn is awaiting settlement (section 0x1E). */
    bool stopping;
    /** Number of retained draft text-snapshot items (section 0x20), read by index. */
    size_t draft_attachment_item_count;
} MingaAgentChat;

/** The prompt's completion popup; `kind` is 0 an `@` mention, 1 a slash command. */
typedef struct MingaAgentChatCompletion {
    uint8_t kind;
    uint8_t selected;
    uint16_t anchor_line;
    uint16_t anchor_col;
    size_t candidate_count;
    MingaBytes note;
} MingaAgentChatCompletion;

/** One completion row; `matches` borrows `match_count` grapheme indices of `name`. */
typedef struct MingaAgentChatCompletionCandidate {
    MingaBytes name;
    MingaBytes detail;
    MingaBytes id;
    MingaBytes tag;
    MingaBytes group;
    const uint16_t *matches;
    size_t match_count;
} MingaAgentChatCompletionCandidate;

/** The pending question card; its steps and options are read by index. */
typedef struct MingaAgentQuestion {
    uint64_t offer;
    bool focused;
    uint8_t step;
    size_t step_count;
    MingaBytes prompt;
    bool multi_select;
    size_t option_count;
    uint8_t highlight;
    MingaBytes typed;
    bool editing;
    uint16_t cursor;
    MingaBytes submit_label;
    MingaBytes queue_note;
} MingaAgentQuestion;

typedef struct MingaAgentQuestionStep {
    MingaBytes header;
    bool answered;
} MingaAgentQuestionStep;

typedef struct MingaAgentQuestionOption {
    MingaBytes label;
    MingaBytes description;
    bool recommended;
    bool checked;
} MingaAgentQuestionOption;

/** The turn a Stop, Continue or queue control names; `sequence` is the queue position, 0 for Stop and Continue. */
typedef struct MingaAgentTurnTarget {
    MingaBytes session_id;
    MingaBytes request_id;
    uint64_t sequence;
} MingaAgentTurnTarget;

/** What the chat shows instead of a live conversation: `kind` 1 starting, 2 failed, 3 unavailable; `remedy` 0 none, 1 retry, 2 set up a provider. */
typedef struct MingaAgentChatLifecycle {
    uint8_t kind;
    MingaBytes reason;
    uint8_t remedy;
    MingaBytes action_label;
    MingaBytes key_hint;
    MingaBytes headline;
    MingaBytes note;
} MingaAgentChatLifecycle;

/** Two BEAM-authored strings: a composer hint (keys, action), a thinking option (level, label) or the context usage (label, detail). */
typedef struct MingaAgentChatPair {
    MingaBytes first;
    MingaBytes second;
} MingaAgentChatPair;

/** Persistent working-folder and remote-host attribution for the open chat's composer badge (section 0x1C). */
typedef struct MingaAgentWorkingFolder {
    uint8_t kind;
    MingaBytes label;
    MingaBytes path;
    MingaBytes detail;
    bool can_move;
    MingaBytes remote_host;
    uint8_t remote_status;
} MingaAgentWorkingFolder;

/** Optional inline recovery action attached to a gui_agent_transcript error row (section 0x1D). */
typedef struct MingaAgentSendErrorRecovery {
    uint32_t message_id;
    uint64_t offer;
    uint8_t kind;
    MingaBytes action_label;
    bool pending;
} MingaAgentSendErrorRecovery;

/** One retained draft text-snapshot item shown as a chip with filename and Remove action (section 0x20). */
typedef struct MingaDraftAttachmentItem {
    uint64_t row_id;
    uint8_t kind;
    MingaBytes label;
    uint32_t byte_size;
} MingaDraftAttachmentItem;

/** Secret-free active model route, credential profile, capabilities, context pressure, and session details key hint (section 0x1F). */
typedef struct MingaAgentModelRouting {
    MingaBytes route_label;
    MingaBytes credential_profile;
    MingaBytes capabilities_label;
    uint8_t context_pressure_percent;
    bool context_pressure_high;
    MingaBytes session_details_hint;
} MingaAgentModelRouting;

/** The window a split conversation's header focuses (section 0x18). */
typedef struct MingaAgentPaneTarget {
    uint16_t window_id;
    uint64_t generation;
} MingaAgentPaneTarget;

/** Returns the conversation the session's last published frame left as a new snapshot the caller frees with `minga_conversation_snapshot_free`. NULL when `handle` is NULL. */
MingaConversationSnapshot *minga_core_conversation_snapshot(const MingaCoreHandle *handle);
/** Frees a snapshot. Safe with NULL. */
void minga_conversation_snapshot_free(MingaConversationSnapshot *snapshot);
/** Writes the committed chat, hidden or not. False only for a NULL snapshot or `out`. */
bool minga_conversation_snapshot_chat(const MingaConversationSnapshot *snapshot, MingaAgentChat *out);
/** Each optional part writes and returns true when the chat holds it. */
bool minga_conversation_snapshot_chat_completion(const MingaConversationSnapshot *snapshot, MingaAgentChatCompletion *out);
bool minga_conversation_snapshot_chat_completion_candidate(const MingaConversationSnapshot *snapshot, size_t index, MingaAgentChatCompletionCandidate *out);
bool minga_conversation_snapshot_chat_question(const MingaConversationSnapshot *snapshot, MingaAgentQuestion *out);
bool minga_conversation_snapshot_chat_question_step(const MingaConversationSnapshot *snapshot, size_t index, MingaAgentQuestionStep *out);
bool minga_conversation_snapshot_chat_question_option(const MingaConversationSnapshot *snapshot, size_t index, MingaAgentQuestionOption *out);
bool minga_conversation_snapshot_chat_stop_target(const MingaConversationSnapshot *snapshot, MingaAgentTurnTarget *out);
bool minga_conversation_snapshot_chat_continue_target(const MingaConversationSnapshot *snapshot, MingaAgentTurnTarget *out);
bool minga_conversation_snapshot_chat_queue_target(const MingaConversationSnapshot *snapshot, MingaAgentTurnTarget *out);
bool minga_conversation_snapshot_chat_lifecycle(const MingaConversationSnapshot *snapshot, MingaAgentChatLifecycle *out);
bool minga_conversation_snapshot_chat_composer_hint(const MingaConversationSnapshot *snapshot, size_t index, MingaAgentChatPair *out);
bool minga_conversation_snapshot_chat_thinking_option(const MingaConversationSnapshot *snapshot, size_t index, MingaAgentChatPair *out);
bool minga_conversation_snapshot_chat_context_usage(const MingaConversationSnapshot *snapshot, MingaAgentChatPair *out);
bool minga_conversation_snapshot_chat_working_folder(const MingaConversationSnapshot *snapshot, MingaAgentWorkingFolder *out);
bool minga_conversation_snapshot_chat_send_error_recovery(const MingaConversationSnapshot *snapshot, MingaAgentSendErrorRecovery *out);
bool minga_conversation_snapshot_chat_model_routing(const MingaConversationSnapshot *snapshot, MingaAgentModelRouting *out);
bool minga_conversation_snapshot_chat_draft_attachment_item(const MingaConversationSnapshot *snapshot, size_t index, MingaDraftAttachmentItem *out);
/** Whether both hold the very chat one gui_agent_chat set; a chat sent again, even unchanged, is a new one. A NULL `previous` stands for a fresh session's hidden chat. */
bool minga_conversation_snapshot_same_chat(const MingaConversationSnapshot *snapshot, const MingaConversationSnapshot *previous);
/** Writes the pane target of the last gui_agent_chat since the last keyframe; false when that chat was hidden or named none. Read it when the conversation's chat changed. */
bool minga_chrome_snapshot_agent_pane_target(const MingaChromeSnapshot *snapshot, MingaAgentPaneTarget *out);

/* --- Agent transcripts (gui_agent_transcript 0x86, gui_subagent_peek_transcript 0xB0) --- */

/** The `transcript` argument: the main transcript, or the open subagent peek's child transcript. */
#define MINGA_TRANSCRIPT_MAIN 0
#define MINGA_TRANSCRIPT_PEEK 1

/**
 * One transcript message, borrowed from the conversation snapshot that returned it until that snapshot is freed.
 * Its address is the message's identity (the shared message's `Arc::as_ptr`): two snapshots return the same pointer
 * exactly when they share the message, and a message a later frame streamed again is a new one. Keep the older
 * snapshot alive while comparing identities, so no freed address can be matched.
 */
typedef struct MingaTranscriptMessage MingaTranscriptMessage;

/** A transcript's state. */
typedef struct MingaTranscript {
    bool seeded;
    uint32_t epoch;
    bool truncated;
    size_t message_count;
} MingaTranscript;

/** Every message's id, body type byte as sent (0x01 to 0x10), a styled assistant's (0x07) line count and an assistant markdown message's (0x0A) block count. */
typedef struct MingaTranscriptMessageHeader {
    uint32_t id;
    uint8_t kind;
    size_t line_count;
    size_t block_count;
} MingaTranscriptMessageHeader;

/** A user, assistant, thinking, system or sent-now message's text; `collapsed` and `duration_ms` are thinking's, `system_level` (0 info, 1 error) a system message's. */
typedef struct MingaTranscriptText {
    MingaBytes text;
    bool collapsed;
    uint32_t duration_ms;
    uint8_t system_level;
} MingaTranscriptText;

typedef struct MingaTranscriptUsage {
    uint32_t input;
    uint32_t output;
    uint32_t cache_read;
    uint32_t cache_write;
    uint32_t cost_micros;
} MingaTranscriptUsage;

/** A 16-byte opaque offer, as sent. */
typedef struct MingaOffer {
    uint8_t bytes[16];
} MingaOffer;

/** A plain (`styled` false: `result`) or styled (`result_line_count` styled lines) tool call; `status`, `auto_approved` and `preview_kind` are wire bytes, `state` the design-token state byte. Each offer is present when its `has_` flag is. */
typedef struct MingaTranscriptToolCall {
    bool styled;
    uint8_t status;
    bool error;
    bool collapsed;
    uint32_t duration_ms;
    MingaBytes name;
    MingaBytes summary;
    uint8_t state;
    MingaBytes step;
    MingaBytes result;
    size_t result_line_count;
    uint8_t auto_approved;
    uint8_t preview_kind;
    size_t preview_line_count;
    bool has_retained_output;
    MingaOffer retained_output_offer;
    bool has_folder_recovery;
    MingaOffer folder_recovery_offer;
    MingaBytes folder_recovery_label;
    MingaBytes folder_recovery_key_hint;
    bool has_source;
    MingaOffer source_offer;
    MingaBytes source_label;
} MingaTranscriptToolCall;

/** An approval card (0x09); its preview lines, access lines and actions are read by index. The key hint's keys are empty while the card's own keys answer it. */
typedef struct MingaTranscriptApproval {
    uint8_t status;
    MingaBytes name;
    MingaBytes summary;
    MingaBytes tool_call_id;
    MingaBytes session_id;
    MingaBytes request_id;
    uint8_t preview_kind;
    size_t preview_line_count;
    size_t access_line_count;
    MingaBytes rule_text;
    size_t action_count;
    MingaBytes key_hint_keys;
    MingaBytes key_hint_action;
} MingaTranscriptApproval;

/** One approval control; `decision` is the agent_approval_decision byte. */
typedef struct MingaTranscriptApprovalAction {
    MingaBytes key;
    uint8_t decision;
    MingaBytes label;
} MingaTranscriptApprovalAction;

/** One styled run; `fg` and `bg` are 0xRRGGBB, `flags` the byte as sent, `url` present exactly when `has_url`. */
typedef struct MingaTranscriptRun {
    MingaBytes text;
    uint32_t fg;
    uint32_t bg;
    uint8_t flags;
    bool has_url;
    MingaBytes url;
} MingaTranscriptRun;

/** One assistant markdown block; `kind` is the kind byte (0x01 to 0x08) and only its own fields are set. Its lines (or table rows/cells) are read by index. */
typedef struct MingaTranscriptMarkdownBlock {
    uint32_t block_id;
    uint8_t kind;
    uint8_t flags;
    uint8_t level;
    uint8_t indent;
    bool ordered;
    uint32_t ordinal;
    uint8_t height;
    MingaBytes language;
    MingaBytes label;
    MingaBytes target_path;
    uint8_t capability_flags;
    size_t line_count;
    size_t table_column_count;
    size_t table_row_count;
} MingaTranscriptMarkdownBlock;

/** The details a gui_agent_transcript_details (0xB9) gave one message. `has_diff` is the wire flag 1; the filename and Stop key are held as sent and may not be UTF-8; empty or 0 means absent. */
typedef struct MingaTranscriptDetails {
    bool has_diff;
    uint32_t lines_added;
    uint32_t lines_removed;
    MingaBytes edit_filename;
    uint64_t started_at_unix_ms;
    MingaBytes stop_key;
    MingaBytes timestamp;
    uint8_t footer_kind;
    MingaBytes footer_label;
    MingaBytes footer_duration;
    uint64_t occurred_at_unix_ms;
    uint32_t turn_number;
} MingaTranscriptDetails;

/** Writes the details of message `index` of a transcript; false when it has none. */
bool minga_conversation_snapshot_message_details(
    const MingaConversationSnapshot *snapshot,
    uint8_t transcript,
    size_t index,
    MingaTranscriptDetails *out);

/** Writes the transcript `transcript` names; false for the peek's while no peek is open. */
bool minga_conversation_snapshot_transcript(const MingaConversationSnapshot *snapshot, uint8_t transcript, MingaTranscript *out);
/** Message `index` of the transcript, borrowed from `snapshot`; NULL when there is none. */
const MingaTranscriptMessage *minga_conversation_snapshot_message(const MingaConversationSnapshot *snapshot, uint8_t transcript, size_t index);
/** Writes up to `capacity` message pointers from message `start` on into `out`; returns how many it wrote. */
size_t minga_conversation_snapshot_messages(const MingaConversationSnapshot *snapshot, uint8_t transcript, size_t start, const MingaTranscriptMessage **out, size_t capacity);
/** Whether both hold the very transcript (constant time); a NULL `previous` is a fresh session's. False may still name equal transcripts. */
bool minga_conversation_snapshot_same_transcript(const MingaConversationSnapshot *snapshot, const MingaConversationSnapshot *previous, uint8_t transcript);
/** Writes the run of `previous`'s messages `snapshot`'s transcript starts with: `previous`'s messages `trim_front ..< trim_front + kept` are its first `kept`, each compared. (0, 0) when nothing is shared or `previous` is NULL. */
bool minga_conversation_snapshot_transcript_overlap(const MingaConversationSnapshot *snapshot, const MingaConversationSnapshot *previous, uint8_t transcript, size_t *out_trim_front, size_t *out_kept);
/** Writes the open peek's child token; false while no peek is open. */
bool minga_conversation_snapshot_peek_token(const MingaConversationSnapshot *snapshot, MingaBytes *out);
bool minga_transcript_message_header(const MingaTranscriptMessage *message, MingaTranscriptMessageHeader *out);
/** Each kind accessor returns false for a message of another kind, and each indexed one when there is no such child. */
bool minga_transcript_message_text(const MingaTranscriptMessage *message, MingaTranscriptText *out);
bool minga_transcript_message_usage(const MingaTranscriptMessage *message, MingaTranscriptUsage *out);
bool minga_transcript_message_tool_call(const MingaTranscriptMessage *message, MingaTranscriptToolCall *out);
/** A tool call's or approval card's preview line. */
bool minga_transcript_message_preview_line(const MingaTranscriptMessage *message, size_t index, MingaBytes *out);
/** A styled assistant's line, or a styled tool call's result line: its run count, then each run. */
bool minga_transcript_message_styled_line(const MingaTranscriptMessage *message, size_t line, size_t *out_run_count);
bool minga_transcript_message_styled_run(const MingaTranscriptMessage *message, size_t line, size_t run, MingaTranscriptRun *out);
bool minga_transcript_message_approval(const MingaTranscriptMessage *message, MingaTranscriptApproval *out);
bool minga_transcript_message_approval_access_line(const MingaTranscriptMessage *message, size_t index, MingaBytes *out);
bool minga_transcript_message_approval_action(const MingaTranscriptMessage *message, size_t index, MingaTranscriptApprovalAction *out);
bool minga_transcript_message_markdown_block(const MingaTranscriptMessage *message, size_t block, MingaTranscriptMarkdownBlock *out);
bool minga_transcript_message_markdown_line(const MingaTranscriptMessage *message, size_t block, size_t line, size_t *out_run_count);
bool minga_transcript_message_markdown_run(const MingaTranscriptMessage *message, size_t block, size_t line, size_t run, MingaTranscriptRun *out);
bool minga_transcript_message_markdown_table_alignment(const MingaTranscriptMessage *message, size_t block, size_t column, uint8_t *out_alignment);
bool minga_transcript_message_markdown_table_cell(const MingaTranscriptMessage *message, size_t block, bool is_header, size_t row, size_t column, size_t *out_run_count);
bool minga_transcript_message_markdown_table_cell_run(const MingaTranscriptMessage *message, size_t block, bool is_header, size_t row, size_t column, size_t run, MingaTranscriptRun *out);

/* --- Subagent peek metadata (gui_subagent_peek 0xAF) --- */

/** The committed peek: its parent window, its started steps (by index), and whether a pane is open. */
typedef struct MingaSubagentPeek {
    uint16_t parent_window_id;
    size_t step_count;
    bool has_pane;
} MingaSubagentPeek;

typedef struct MingaSubagentPeekStep {
    uint32_t entry_id;
    MingaBytes token;
    MingaBytes label;
    MingaBytes report;
} MingaSubagentPeekStep;

/** The open pane; `state` is the design-token state byte, `flags` the byte as sent. Its siblings are read by index. */
typedef struct MingaSubagentPeekPane {
    uint16_t window_id;
    MingaRect parent_rect;
    MingaRect peek_rect;
    MingaBytes token;
    MingaBytes parent;
    MingaBytes title;
    uint8_t state;
    MingaBytes elapsed;
    uint16_t index;
    size_t sibling_count;
    MingaBytes brief;
    MingaBytes result;
    MingaBytes prompt;
    uint32_t cursor_row;
    uint32_t cursor_column;
    uint8_t flags;
    MingaBytes notice;
} MingaSubagentPeekPane;

typedef struct MingaSubagentPeekSibling {
    MingaBytes token;
    MingaBytes title;
    uint8_t state;
} MingaSubagentPeekSibling;

/** Writes the committed peek; false when none is open (no pane and no step since the last keyframe). */
bool minga_chrome_snapshot_subagent_peek(const MingaChromeSnapshot *snapshot, MingaSubagentPeek *out);
bool minga_chrome_snapshot_subagent_peek_step(const MingaChromeSnapshot *snapshot, size_t index, MingaSubagentPeekStep *out);
bool minga_chrome_snapshot_subagent_peek_pane(const MingaChromeSnapshot *snapshot, MingaSubagentPeekPane *out);
bool minga_chrome_snapshot_subagent_peek_sibling(const MingaChromeSnapshot *snapshot, size_t index, MingaSubagentPeekSibling *out);
/** Whether both hold the very peek one frame sent; a NULL `previous` is the empty chrome. */
bool minga_chrome_snapshot_same_subagent_peek(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

typedef struct MingaSubagentPeekDetails {
    uint16_t window_id;
    MingaBytes token;
    MingaBytes assignment;
    MingaBytes model;
    uint8_t model_source;
    MingaBytes thinking_level;
    uint8_t thinking_source;
    size_t brief_block_count;
} MingaSubagentPeekDetails;

typedef struct MingaBriefMarkdownBlock {
    uint32_t block_id;
    uint8_t kind;
    uint8_t level;
    uint8_t flags;
    uint32_t number;
    MingaBytes language;
    MingaBytes code;
    size_t run_count;
    size_t line_count;
    size_t header_cell_count;
    size_t row_count;
} MingaBriefMarkdownBlock;

typedef struct MingaBriefStyledRun {
    MingaBytes text;
    uint32_t fg;
    uint32_t bg;
    uint8_t flags;
    MingaBytes url;
} MingaBriefStyledRun;

typedef struct MingaBriefTableHeaderCell {
    uint8_t alignment;
    size_t run_count;
} MingaBriefTableHeaderCell;

bool minga_chrome_snapshot_subagent_peek_details(const MingaChromeSnapshot *snapshot, MingaSubagentPeekDetails *out);
bool minga_chrome_snapshot_subagent_peek_brief_block(const MingaChromeSnapshot *snapshot, size_t index, MingaBriefMarkdownBlock *out);
bool minga_chrome_snapshot_subagent_peek_brief_run(const MingaChromeSnapshot *snapshot, size_t block_index, size_t run_index, MingaBriefStyledRun *out);
bool minga_chrome_snapshot_subagent_peek_brief_line_len(const MingaChromeSnapshot *snapshot, size_t block_index, size_t line_index, size_t *out);
bool minga_chrome_snapshot_subagent_peek_brief_line_run(const MingaChromeSnapshot *snapshot, size_t block_index, size_t line_index, size_t run_index, MingaBriefStyledRun *out);
bool minga_chrome_snapshot_subagent_peek_brief_table_header(const MingaChromeSnapshot *snapshot, size_t block_index, size_t col_index, MingaBriefTableHeaderCell *out);
bool minga_chrome_snapshot_subagent_peek_brief_table_header_run(const MingaChromeSnapshot *snapshot, size_t block_index, size_t col_index, size_t run_index, MingaBriefStyledRun *out);
bool minga_chrome_snapshot_subagent_peek_brief_table_cell_len(const MingaChromeSnapshot *snapshot, size_t block_index, size_t row_index, size_t col_index, size_t *out);
bool minga_chrome_snapshot_subagent_peek_brief_table_cell_run(const MingaChromeSnapshot *snapshot, size_t block_index, size_t row_index, size_t col_index, size_t run_index, MingaBriefStyledRun *out);
bool minga_chrome_snapshot_same_subagent_peek_details(const MingaChromeSnapshot *snapshot, const MingaChromeSnapshot *previous);

/** Pops the next queued effect into `out_effect`. Returns false when the effect queue is empty. */
bool minga_core_take_effect(MingaCoreHandle *handle, MingaCoreEffect *out_effect);

/** Frees buffers owned by a `MingaCoreEffect`. Safe on empty/zero structs. */
void minga_core_free_effect(MingaCoreEffect effect);

/**
 * What the shell does after one application quit transition, in order: send the request, reply to the waiting host or quit the application, present `failure`, restore focus.
 * `reply_to_host`: 0 none, 1 terminate, 2 cancel or release. `disposition`: 0 none, 1 no pending quit, 2 approved termination, 3 cancelled termination, 4 awaiting confirmation.
 * Free with `minga_core_free_quit_directives`.
 */
typedef struct MingaQuitDirectives {
    bool has_request;
    uint32_t request_id;
    uint8_t reply_to_host;
    bool quit_application;
    bool restore_focus;
    bool pending;
    uint8_t disposition;
    MingaByteBuffer failure;
} MingaQuitDirectives;

/**
 * Reports one host lifecycle event to the quit handshake. Events: 0 Quit chosen (`flag` = waiting for the first frame), 1 startup finished, 2 request written (`flag` = delivered), 3 core exited, 4 connection replaced, 5 transport closed, 6 transport recovery expired, 7 startup failed.
 * Returns false for an unknown event or null pointers.
 */
bool minga_core_quit_event(MingaCoreHandle *handle, uint8_t event, bool flag, MingaQuitDirectives *out);

/** Applies one application_quit_response. Returns false, writing nothing, when it does not match the active request. */
bool minga_core_quit_receive(
    MingaCoreHandle *handle,
    uint32_t request_id,
    uint8_t outcome,
    uint16_t dirty_count,
    const uint8_t *buffer_name,
    size_t buffer_name_len,
    const uint8_t *detail,
    size_t detail_len,
    MingaQuitDirectives *out
);

/** Writes the active quit request id (0 when none) and returns the phase: 0 idle, 1 waiting for startup, 2 awaiting the answer, 3 the core's prompt is asking, 4 proceeding. */
uint8_t minga_core_quit_phase(MingaCoreHandle *handle, uint32_t *out_request_id);

/** Frees the failure text owned by a MingaQuitDirectives. */
void minga_core_free_quit_directives(MingaQuitDirectives directives);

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

/** Encodes a `{:packet, 4}`-framed `ready` (0x03) packet with `text_inset` and echoed `conn_epoch`. */
bool minga_core_encode_ready_with_epoch(
    uint16_t width,
    uint16_t height,
    const MingaCapabilities *caps,
    uint16_t protocol_version,
    uint8_t text_inset,
    uint32_t conn_epoch,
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

/** Encodes a `{:packet, 4}`-framed `paste_event` (0x06) packet. Fails if `text_len > 65535`. */
bool minga_core_encode_paste(
    const uint8_t *text_ptr,
    size_t text_len,
    MingaByteBuffer *out_buf
);

/**
 * Encodes one `{:packet, 4}`-framed frontend-to-BEAM message from a `MingaOutboundMessage`.
 * Returns false when the descriptor names no message this frontend sends, holds a value outside a
 * closed vocabulary, or a field does not fit its wire format.
 */
bool minga_core_encode_outbound(
    const MingaOutboundMessage *message,
    MingaByteBuffer *out_buf
);

/** Frames an already encoded payload as one `{:packet, 4}` packet. Returns false for an empty or oversized payload. */
bool minga_core_frame_packet(
    const uint8_t *ptr,
    size_t len,
    MingaByteBuffer *out_buf
);

/* --- Editor snapshot (rust/minga-macos-core/src/ffi/editor.rs) --- */

/**
 * The committed editor panes of one published frame: every window's rows, cursor, overlays,
 * geometry, scroll presentation and resident semantics, with what the chrome keeps beside each
 * window and the editor-wide facts. Immutable and safe to read on any thread. Every pointer it
 * returns borrows from it and stays valid until `minga_editor_snapshot_free`.
 */
typedef struct MingaEditorSnapshot MingaEditorSnapshot;

/** Opaque per-pane histories for one dispatcher. Confine access to a single serial queue or actor. */
typedef struct MingaScrollEditHistory MingaScrollEditHistory;

/** Creates a history; release it with `minga_scroll_edit_history_free`. */
MingaScrollEditHistory *minga_scroll_edit_history_new(void);

/** Frees a history. Safe with NULL. */
void minga_scroll_edit_history_free(MingaScrollEditHistory *history);

/** Discards all history for a pane that reset or closed. */
void minga_scroll_edit_history_reset(MingaScrollEditHistory *history, uint16_t window_id);

/** Records the transition to the pane's sequence in `snapshot`, borrowed only for this call. */
void minga_scroll_edit_history_record(
    MingaScrollEditHistory *history,
    const MingaEditorSnapshot *snapshot,
    uint16_t window_id,
    uint64_t from_seq
);

/** Rebases a pending line, or clamps the original line when an exact chain is unavailable. */
uint32_t minga_scroll_edit_history_rebase(
    const MingaScrollEditHistory *history,
    uint16_t window_id,
    uint32_t line,
    uint64_t from_seq,
    uint64_t to_seq,
    uint32_t max_fallback_line
);

/** What no single window owns. `cursor_shape` is the wire byte (0 block, 1 beam, 2 underline); a `has_*` flag false means no frame since the last keyframe sent the command (the cursor shape: since the connection began). The presentation target is the published frame's own, or none. */
typedef struct MingaEditorChrome {
    bool has_cursor_shape;
    uint8_t cursor_shape;
    bool has_gutter_separator;
    uint16_t gutter_separator_col;
    uint32_t gutter_separator_rgb;
    bool has_split_separators;
    uint32_t split_separator_rgb;
    size_t vertical_separator_count;
    size_t horizontal_separator_count;
    bool has_presentation_target;
    uint64_t presentation_target_token;
    uint16_t presentation_target_window_id;
    uint32_t presentation_target_revision;
    bool presentation_target_focus_required;
    uint16_t line_spacing_x100;
    bool has_cursor_animation;
    bool cursor_animation_enabled;
} MingaEditorChrome;

/** One vertical split line at `col`, from `start_row` to `end_row`. */
typedef struct MingaVerticalSeparator {
    uint16_t col;
    uint16_t start_row;
    uint16_t end_row;
} MingaVerticalSeparator;

/** One horizontal split line on `row`, from `col`, `width` cells long. */
typedef struct MingaHorizontalSeparator {
    uint16_t row;
    uint16_t col;
    uint16_t width;
} MingaHorizontalSeparator;

/** A committed window's scalars and the counts of its lists. `store_mode` is 0 windowed, 1 resident, 2 wrapped resident; `cursor_shape` the wire byte. A `has_*` flag false means the window holds no such section. The anchor is where a resident window's committed top resolved, and `last_text_line` the document's last line of text, which a scroll may bring to the top. */
typedef struct MingaEditorWindow {
    uint16_t window_id;
    uint32_t content_epoch;
    uint8_t store_mode;
    bool cursor_visible;
    uint16_t cursor_row;
    uint16_t cursor_col;
    uint8_t cursor_shape;
    uint16_t scroll_left;
    size_t row_count;
    uint64_t line_total;
    size_t hidden_range_count;
    bool has_selection;
    uint8_t selection_type;
    uint16_t selection_start_row;
    uint16_t selection_start_col;
    uint16_t selection_end_row;
    uint16_t selection_end_col;
    size_t search_match_count;
    size_t diagnostic_count;
    size_t document_highlight_count;
    size_t annotation_count;
    bool has_cursorline;
    uint16_t cursorline_row;
    uint32_t cursorline_rgb;
    bool has_anchor;
    uint64_t anchor_row;
    uint64_t anchor_line;
    uint32_t last_text_line;
    bool source_line_shifts_known;
    bool has_semantics;
    /** The accepted publication that supplied or removed the scroll presentation. Compare only for equality. */
    uint64_t scroll_presentation_revision;
} MingaEditorWindow;

/** A window's pane geometry (section 0x08). Its hit regions are read by index. */
typedef struct MingaPaneGeometry {
    uint16_t window_id;
    MingaRect total_rect;
    MingaRect content_rect;
    MingaRect text_rect;
    MingaRect gutter_rect;
    MingaRect clip_rect;
    uint32_t viewport_top;
    uint16_t viewport_left;
    uint16_t viewport_rows;
    uint16_t viewport_cols;
    uint32_t viewport_total_lines;
    uint32_t viewport_visual_row_offset;
    uint32_t viewport_total_visual_rows;
    uint16_t line_number_width;
    uint16_t sign_col_width;
    size_t hit_region_count;
} MingaPaneGeometry;

/** One pointer hit region of a pane: `kind` is the wire byte, `id` the window it belongs to. */
typedef struct MingaHitRegion {
    uint8_t kind;
    MingaRect rect;
    uint16_t id;
} MingaHitRegion;

/** A window's scroll presentation (section 0x0A), as sent. */
typedef struct MingaScrollPresentation {
    uint16_t window_id;
    uint8_t flags;
    uint32_t anchor_top;
    uint16_t anchor_left;
    uint16_t anchor_visual_row_offset;
    uint32_t visible_start_line;
    uint32_t visible_end_line;
    uint32_t overscan_start_line;
    uint32_t overscan_end_line;
    uint32_t content_epoch;
    uint32_t layout_generation;
    uint32_t scroll_seq;
    uint32_t horizontal_pan_ack;
    uint16_t horizontal_pan_limit;
    uint32_t scroll_ack;
    uint64_t authoritative_scroll_seq;
    uint32_t fold_generation;
    uint64_t buffer_sequence;
} MingaScrollPresentation;

/** One range of store rows a closed fold hides. */
typedef struct MingaHiddenRange {
    uint64_t start_row;
    uint64_t row_count;
} MingaHiddenRange;

/** A viewport-relative overlay range: a search match (`kind` is `is_current`), a diagnostic (`kind` is the severity) or a document highlight (`kind` is the highlight kind). A search match is one row, so its end row is its start row. */
typedef struct MingaOverlayRange {
    uint16_t start_row;
    uint16_t start_col;
    uint16_t end_row;
    uint16_t end_col;
    uint8_t kind;
} MingaOverlayRange;

/** One line annotation of section 0x07. `kind` is the wire byte; `text` is the model's checked text. */
typedef struct MingaWindowAnnotation {
    uint32_t row;
    uint8_t kind;
    uint32_t fg;
    uint32_t bg;
    MingaBytes text;
} MingaWindowAnnotation;

/** One inline object of a row. `kind` is the wire byte; the labels are the model's checked text. */
typedef struct MingaInlineObject {
    uint16_t start_col;
    uint16_t end_col;
    uint8_t kind;
    uint32_t object_id;
    MingaBytes label;
    MingaBytes accessibility_label;
} MingaInlineObject;

/** What the last `gui_resident_semantics` left for a resident window. Rows are store indices; `selection_type` is the wire byte (0 when there is no selection). */
typedef struct MingaResidentSemantics {
    uint32_t content_epoch;
    uint32_t revision;
    uint32_t row_revision;
    uint32_t row_count;
    uint64_t first_row_id;
    uint64_t last_row_id;
    bool cursor_eligible;
    uint32_t cursor_row;
    uint16_t cursor_col;
    bool has_cursorline;
    uint32_t cursorline_row;
    uint32_t cursorline_rgb;
    bool has_selection;
    uint8_t selection_type;
    uint32_t selection_start_row;
    uint16_t selection_start_col;
    uint32_t selection_end_row;
    uint16_t selection_end_col;
    uint8_t tab_width;
    uint16_t active_guide_col;
    size_t guide_col_count;
} MingaResidentSemantics;

/** A resident diagnostic in store rows. `severity` is the wire byte. */
typedef struct MingaResidentDiagnostic {
    uint32_t start_row;
    uint16_t start_col;
    uint32_t end_row;
    uint16_t end_col;
    uint8_t severity;
} MingaResidentDiagnostic;

/** What the chrome keeps beside window `window_id`, apart from its gutter and guides. A `has_*` flag false means the window holds no such value. The pane label strings are the bytes the BEAM sent; `file_identity_flags` is the wire byte. The accessibility label and ranges are the last whole window command's section, and the accessible cursor the last one an accessibility section or an overlay delta named. */
typedef struct MingaPaneChrome {
    bool has_presentation_id;
    uint64_t presentation_id;
    bool has_file_identity;
    uint8_t file_identity_flags;
    MingaBytes file_basename;
    MingaBytes file_directory;
    MingaBytes file_qualifier;
    bool has_file_icon;
    MingaBytes file_icon;
    uint32_t file_icon_rgb;
    bool has_review_source;
    uint32_t review_source_ordinal;
    uint32_t review_source_total;
    MingaBytes review_source_path;
    uint64_t accessibility_generation;
    bool has_accessibility;
    MingaBytes accessibility_label;
    size_t accessibility_range_count;
    bool has_accessibility_cursor;
    uint16_t accessibility_cursor_row;
    uint32_t accessibility_cursor_utf16;
    size_t minga_cursor_count;
} MingaPaneChrome;

/** One accessibility selection range, row-local UTF-16. */
typedef struct MingaAccessibilityRange {
    uint16_t row;
    uint32_t start_utf16;
    uint32_t end_utf16;
} MingaAccessibilityRange;

/** One task cursor, in the row with id `row_id`. Its strings are the bytes the BEAM sent. */
typedef struct MingaTaskCursor {
    uint64_t row_id;
    uint32_t column;
    uint32_t label_column;
    MingaBytes title;
    MingaBytes target;
    MingaBytes label;
} MingaTaskCursor;

/** Window `window_id`'s committed gutter. `line_number_style` is the wire byte. A resident gutter's entries are the exceptions to its defaults, keyed by source line; a dense gutter's are keyed by the line each entry names, the first entry for a line winning. The overview and review marks are read in bulk, each with one call; their ids let a reader keep the marks it already read. */
typedef struct MingaEditorGutter {
    uint16_t content_row;
    uint16_t content_col;
    uint16_t content_height;
    uint16_t content_width;
    bool is_active;
    bool has_config;
    uint32_t cursor_line;
    uint8_t line_number_style;
    uint16_t line_number_width;
    uint16_t sign_col_width;
    size_t entry_count;
    size_t dense_entry_count;
    bool is_resident;
    uint32_t resident_content_epoch;
    uint32_t resident_line_count;
    bool has_cursor_diagnostic;
    MingaBytes cursor_diagnostic;
    bool has_overview;
    uint64_t overview_revision;
    size_t overview_mark_count;
    /** The identity of the committed overview marks. Two snapshots alive at the same time report the same id exactly when they share the marks, as a retain or a frame that sent no gutter keeps them. */
    size_t overview_marks_id;
    size_t review_mark_count;
    /** The identity of the committed review marks, compared as `overview_marks_id` is. */
    size_t review_marks_id;
    bool has_authorship;
} MingaEditorGutter;

/** One gutter entry. `sign_text` is the bytes the BEAM sent. */
typedef struct MingaGutterEntry {
    uint32_t buf_line;
    uint8_t display_type;
    uint8_t sign_type;
    uint32_t fold_end_line;
    uint32_t sign_rgb;
    MingaBytes sign_text;
} MingaGutterEntry;

/** One diagnostic overview mark: a source line and the wire severity byte. */
typedef struct MingaOverviewMark {
    uint32_t line;
    uint8_t severity;
} MingaOverviewMark;

/** One review row mark: the exact row id and the wire kind byte (1 removed, 2 added). */
typedef struct MingaReviewMark {
    uint64_t row_id;
    uint8_t kind;
} MingaReviewMark;

/** Window `window_id`'s last `gui_indent_guides`: the tab width, the guide that holds the cursor (0xFFFF for none) and the counts of its guide columns and per-line levels. `has_levels` is false when the payload ended after the guide columns. */
typedef struct MingaIndentGuides {
    uint8_t tab_width;
    uint16_t active_guide_col;
    size_t guide_col_count;
    bool has_levels;
    size_t level_count;
} MingaIndentGuides;

/** Returns the editor panes the session's last published frame left, as a new snapshot the caller owns and frees with `minga_editor_snapshot_free`. NULL when `handle` is NULL. Take it at the same settlement as `minga_core_chrome_snapshot`, so both describe one frame. */
MingaEditorSnapshot *minga_core_editor_snapshot(const MingaCoreHandle *handle);

/** Frees a snapshot. Safe with NULL. */
void minga_editor_snapshot_free(MingaEditorSnapshot *snapshot);

/** The number of committed windows. */
size_t minga_editor_snapshot_window_count(const MingaEditorSnapshot *snapshot);

/** Writes the id of the window at `index`, in ascending id order. */
bool minga_editor_snapshot_window_id(const MingaEditorSnapshot *snapshot, size_t index, uint16_t *out);

/** Writes the active editor window: the focus owner's window when the snapshot holds it, else the window whose gutter is active. Returns false when neither names one. */
bool minga_editor_snapshot_active_window_id(const MingaEditorSnapshot *snapshot, uint16_t *out);

/** Writes the editor-wide facts. Returns false only for NULL. */
bool minga_editor_snapshot_chrome(const MingaEditorSnapshot *snapshot, MingaEditorChrome *out);

/** Writes vertical split separator `index`. */
bool minga_editor_snapshot_vertical_separator(const MingaEditorSnapshot *snapshot, size_t index, MingaVerticalSeparator *out);

/** Writes horizontal split separator `index`. */
bool minga_editor_snapshot_horizontal_separator(const MingaEditorSnapshot *snapshot, size_t index, MingaHorizontalSeparator *out);

/** A list of window ids, ascending, borrowed from the snapshot until `minga_editor_snapshot_free`. `ptr` is NULL when `len` is 0. */
typedef struct MingaWindowIds {
    const uint16_t *ptr;
    size_t len;
} MingaWindowIds;

/**
 * What the frame the snapshot publishes changed. On a keyframe every window counts as changed whatever the lists hold.
 * `content_changed`: windows whose content (rows, overlays, viewport or resident semantics) the frame changed.
 * `chrome_changed`: windows whose gutter, indent guides or text presentation the frame sent.
 * `full_refresh`: windows the frame last sent whole with `full_refresh` set and no later delta changed.
 * `rows_changed`: windows whose rows the frame replaced, spliced or changed.
 * `state_changed`: windows whose rows, overlays or viewport the frame changed.
 * `editor_changed`: the frame sent an editor-wide command (cursor shape, link cursor, presentation target, gutter separator, cursorline, split separators, cursor animation, line spacing, registered font).
 * `text_metrics_changed`: the frame sent line spacing or a registered font.
 * `has_line_spacing` and `has_cursor_animation`: the frame sent the command; the value is the last one it sent.
 */
typedef struct MingaFrameFacts {
    bool keyframe;
    bool editor_changed;
    bool text_metrics_changed;
    bool has_line_spacing;
    uint16_t line_spacing_x100;
    bool has_cursor_animation;
    bool cursor_animation_enabled;
    MingaWindowIds content_changed;
    MingaWindowIds chrome_changed;
    MingaWindowIds full_refresh;
    MingaWindowIds rows_changed;
    MingaWindowIds state_changed;
} MingaFrameFacts;

/** Writes what the snapshot's frame changed. Returns false only for NULL. */
bool minga_editor_snapshot_frame_facts(const MingaEditorSnapshot *snapshot, MingaFrameFacts *out);

/** Writes window `window_id`'s scalars and list counts. */
bool minga_editor_snapshot_window(const MingaEditorSnapshot *snapshot, uint16_t window_id, MingaEditorWindow *out);

/** Writes window `window_id`'s pane geometry. Returns false when the window holds none. */
bool minga_editor_snapshot_geometry(const MingaEditorSnapshot *snapshot, uint16_t window_id, MingaPaneGeometry *out);

/** Writes hit region `index` of window `window_id`'s pane geometry. */
bool minga_editor_snapshot_hit_region(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaHitRegion *out);

/** Writes window `window_id`'s scroll presentation. Returns false when the window holds none. */
bool minga_editor_snapshot_scroll_presentation(const MingaEditorSnapshot *snapshot, uint16_t window_id, MingaScrollPresentation *out);

/** Writes hidden range `index` of window `window_id`, ascending. */
bool minga_editor_snapshot_hidden_range(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaHiddenRange *out);

/** Writes search match `index` of window `window_id`. */
bool minga_editor_snapshot_search_match(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaOverlayRange *out);

/** Writes diagnostic range `index` of window `window_id`. */
bool minga_editor_snapshot_diagnostic(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaOverlayRange *out);

/** Writes document highlight `index` of window `window_id`. */
bool minga_editor_snapshot_document_highlight(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaOverlayRange *out);

/** Writes line annotation `index` of window `window_id`. */
bool minga_editor_snapshot_annotation(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaWindowAnnotation *out);

/** Writes store row `index` of window `window_id`, hidden rows included. `text_ptr` borrows the row's text, zero-copy. */
bool minga_editor_snapshot_row(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaWindowRowView *out);

/** Writes the row of window `window_id` whose id is `row_id`. */
bool minga_editor_snapshot_row_by_id(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint64_t row_id, MingaWindowRowView *out);

/** Writes up to `capacity` of the highlight spans of store row `index` of window `window_id` into `out`, in the order sent, and returns how many it wrote. Size `out` by the row's `span_count`. */
size_t minga_editor_snapshot_row_spans(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaRowSpan *out, size_t capacity);

/** Writes inline object `object` of store row `index` of window `window_id`. */
bool minga_editor_snapshot_row_inline_object(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, size_t object, MingaInlineObject *out);

/** The rows source line `first_line`'s group spans in a window's row store: the row that carries the group's count (`count_row`, standing for `line_count` lines from `first_line`) and the rows after it that stand for none. `first_row` is where the group starts: the counting row, or row 0 for the group of line 0, which also holds the rows before its counting row. */
typedef struct MingaLineGroup {
    uint64_t first_row;
    uint64_t count_row;
    uint64_t first_line;
    uint32_t line_count;
} MingaLineGroup;

/** The number of source lines in the rows of `window_id` before store row `index`, or the line total for an index at or past the end; 0 for a window the snapshot does not hold. Logarithmic in the row count. */
uint64_t minga_editor_snapshot_lines_before(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint64_t index);

/** Writes the group that holds source line `line` of `window_id`. False when the store holds no more than `line` lines. Logarithmic in the row count. */
bool minga_editor_snapshot_line_group(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint64_t line, MingaLineGroup *out);

/** Writes the store row the resident anchor (`line`, `offset`) names: the first row of the line's group plus `offset` rows, while still on the group's first line. False when the store has no such line or the offset leaves it. */
bool minga_editor_snapshot_resolve_anchor(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint32_t line, uint32_t offset, uint64_t *out);

/** Writes the clamped visible rank of a requested anchor in the committed resident window. False for a missing, windowed or empty window, or a target hidden by a fold. */
bool minga_editor_snapshot_resident_clamped_rank(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint32_t line, uint16_t offset, uint64_t *out);

/** Writes the source line store row `index` of `window_id` is on now: the line it was sent with in a windowed store, the first line of its group in a resident one. False for a row the store does not hold. Logarithmic in the row count. */
bool minga_editor_snapshot_row_line(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint64_t index, uint64_t *out);

/** One store row's header: what identifies its rendering, and the source line it is on now. */
typedef struct MingaRowHeader {
    uint64_t row_id;
    /** The source line the row is on now, as `minga_editor_snapshot_row_line` reports it. */
    uint64_t line;
    uint32_t content_hash;
    uint32_t source_lines;
    /** 0=normal, 1=fold_start, 2=virtual, 3=block_decoration, 4=wrap_continuation. */
    uint8_t row_type;
} MingaRowHeader;

/** Writes the headers of up to `capacity` store rows of `window_id`, from store index `start` on, into `out`, and returns how many it wrote, which is fewer at the end of the store. One call reads a run of rows without their text or spans: logarithmic in the row count to find the first, and constant for each row after it. */
size_t minga_editor_snapshot_row_headers(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t start, MingaRowHeader *out, size_t capacity);

/** The first store row of source line `line` in `window_id`, or the row count when no row has it; 0 for a window the snapshot does not hold. */
uint64_t minga_editor_snapshot_first_row_of_line(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint32_t line);

/** Writes window `window_id`'s resident semantics. Returns false when it holds none. */
bool minga_editor_snapshot_semantics(const MingaEditorSnapshot *snapshot, uint16_t window_id, MingaResidentSemantics *out);

/** Writes resident guide column `index` of window `window_id`. */
/** Writes resident guide column `index` of window `window_id`. */
bool minga_editor_snapshot_semantics_guide_col(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, uint16_t *out);

/** Writes the indent-guide level of store row `row` of window `window_id`. */
bool minga_editor_snapshot_semantics_guide_level(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t row, uint16_t *out);

/** The number of resident diagnostics that cover store row `row` of window `window_id`; read them with `minga_editor_snapshot_semantics_diagnostics`. */
size_t minga_editor_snapshot_semantics_diagnostic_count(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint32_t row);

/** Writes up to `capacity` of the resident diagnostics covering store row `row` of window `window_id` into `out`, by first row and then in the order sent, and returns how many it wrote. The covering set is found once per call, so read a row's diagnostics in one call sized by `minga_editor_snapshot_semantics_diagnostic_count`. */
size_t minga_editor_snapshot_semantics_diagnostics(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint32_t row, MingaResidentDiagnostic *out, size_t capacity);

/** The number of resident annotations on store row `row` of window `window_id`. */
size_t minga_editor_snapshot_semantics_annotation_count(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint32_t row);

/** Writes resident annotation `index` on store row `row` of window `window_id`. Its `row` is `row`. */
bool minga_editor_snapshot_semantics_annotation(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint32_t row, size_t index, MingaWindowAnnotation *out);

/** Writes what the chrome keeps beside window `window_id`. Returns false when the chrome holds nothing for it. */
bool minga_editor_snapshot_pane_chrome(const MingaEditorSnapshot *snapshot, uint16_t window_id, MingaPaneChrome *out);

/** Writes accessibility selection range `index` of window `window_id`. */
bool minga_editor_snapshot_accessibility_range(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaAccessibilityRange *out);

/** Writes task cursor `index` of window `window_id`, primary first. */
bool minga_editor_snapshot_task_cursor(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaTaskCursor *out);

/** Writes window `window_id`'s gutter. Returns false when the window has none. */
bool minga_editor_snapshot_gutter(const MingaEditorSnapshot *snapshot, uint16_t window_id, MingaEditorGutter *out);

/** Writes the gutter entry window `window_id`'s gutter holds for source line `line`. */
bool minga_editor_snapshot_gutter_entry(const MingaEditorSnapshot *snapshot, uint16_t window_id, uint32_t line, MingaGutterEntry *out);

/** Writes entry `index` of `window_id`'s dense gutter, in the order sent: the entry for store row `index` of its windowed rows. False for a resident gutter. */
bool minga_editor_snapshot_gutter_dense_entry(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, MingaGutterEntry *out);

/** Writes up to `capacity` of window `window_id`'s diagnostic overview marks into `out`, ascending by line, and returns how many it wrote. Size `out` by the gutter's `overview_mark_count`. */
size_t minga_editor_snapshot_overview_marks(const MingaEditorSnapshot *snapshot, uint16_t window_id, MingaOverviewMark *out, size_t capacity);

/** Writes up to `capacity` of window `window_id`'s review marks into `out`, in the order sent, and returns how many it wrote. Size `out` by the gutter's `review_mark_count`. */
size_t minga_editor_snapshot_review_marks(const MingaEditorSnapshot *snapshot, uint16_t window_id, MingaReviewMark *out, size_t capacity);

/** Window `window_id`'s committed authorship, or NULL when its gutter carries none. Read it with the `minga_authorship_*` accessors; it borrows from the snapshot. */
const MingaAuthorship *minga_editor_snapshot_authorship(const MingaEditorSnapshot *snapshot, uint16_t window_id);

/** Writes window `window_id`'s indent guides. Returns false when it has none. */
bool minga_editor_snapshot_indent_guides(const MingaEditorSnapshot *snapshot, uint16_t window_id, MingaIndentGuides *out);

/** Writes guide column `index` of window `window_id`'s indent guides. */
bool minga_editor_snapshot_indent_guide_col(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, uint16_t *out);

/** Writes the indent level of visible line `index` of window `window_id`'s indent guides. */
bool minga_editor_snapshot_indent_level(const MingaEditorSnapshot *snapshot, uint16_t window_id, size_t index, uint8_t *out);


#ifdef __cplusplus
}
#endif

#endif /* MINGA_MACOS_CORE_H */
