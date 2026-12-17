//! The editor popups of a [`MingaChromeSnapshot`]: completion (`gui_completion`, 0x80) with its selection (`gui_completion_selection`, 0xA6), the hover popup (`gui_hover_popup`, 0x81) with its offer (`gui_hover_action`, 0x96), signature help (`gui_signature_help`, 0x82) and the float popup (`gui_float_popup`, 0x83).
//!
//! Each surface has a header accessor that writes its scalars and child counts, indexed child accessors for its rows, and a `same_*` check that says whether two snapshots hold the very command one frame sent (Arc identity), so the shell applies each command once. Completion also has [`minga_chrome_snapshot_same_completion_selection`], which says whether two snapshots hold the very selection one frame sent, so the shell reconciles its local preview with each selection once. Styled documentation lines, which hover and completion share, are read with [`minga_chrome_snapshot_rich_line`] and [`minga_chrome_snapshot_rich_segment`] from the source a `MINGA_RICH_LINES_*` constant names. Every byte pointer borrows from the snapshot and stays valid until `minga_chrome_snapshot_free`. Strings are the bytes the BEAM sent, unchecked.

use minga_frontend_core::Chrome;
use minga_wire::hand::rich_lines::{Line, LineType, Segment, SegmentStyle};

use super::overlays::{NO_BYTES, bytes, read_into, same};
use super::{MingaBytes, MingaChromeSnapshot};

/// The open hover popup's lines.
pub const MINGA_RICH_LINES_HOVER: u8 = 0;
/// The documentation merged into the open completion.
pub const MINGA_RICH_LINES_COMPLETION: u8 = 1;
/// The documentation of the selection sent since the last completion command.
pub const MINGA_RICH_LINES_COMPLETION_SELECTION: u8 = 2;

/// The open completion. `selected_item_id` is the command's, replaced by a selection merged since; `incomplete` is the wire byte. Its items are read by index, its merged documentation from `MINGA_RICH_LINES_COMPLETION`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaCompletion {
    pub anchor_row: u16,
    pub anchor_col: u16,
    pub selected_offset: u16,
    pub selected_item_id: MingaBytes,
    pub total_count: u32,
    pub matched_count: u32,
    pub incomplete: u8,
    pub generation: u32,
    pub item_count: usize,
    pub documentation_line_count: usize,
}

/// One completion item; `kind` is its `completion_kind` wire byte. Its match ranges are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaCompletionItem {
    pub kind: u8,
    pub label: MingaBytes,
    pub detail: MingaBytes,
    pub id: MingaBytes,
    pub source: MingaBytes,
    pub match_range_count: usize,
}

/// A matched run of a completion label, in UTF-16 code units.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaCompletionMatchRange {
    pub start: u16,
    pub length: u16,
}

/// The `gui_completion_selection` sent since the last completion command, as sent. Its documentation is read from `MINGA_RICH_LINES_COMPLETION_SELECTION`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaCompletionSelection {
    pub generation: u32,
    pub selected_item_id: MingaBytes,
    pub documentation_line_count: usize,
}

/// One styled documentation line; `line_type` is its wire byte. Its segments are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaRichLine {
    pub line_type: u8,
    pub segment_count: usize,
}

/// One styled run. `style` is its wire byte; `rgb` and `flags` (bit 0 bold, 1 italic, 2 underline) are set for style 13, `link_id` for styles 14 and 15, and are 0 otherwise.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaRichSegment {
    pub style: u8,
    pub rgb: u32,
    pub flags: u8,
    pub link_id: u16,
    pub text: MingaBytes,
}

/// The visible hover popup and its footer offer. `focused` is the wire byte; the offer fields are set when `has_offer`. Its lines are read from `MINGA_RICH_LINES_HOVER`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaHoverPopup {
    pub anchor_row: u16,
    pub anchor_col: u16,
    pub focused: u8,
    pub scroll_offset: u16,
    pub line_count: usize,
    pub has_offer: bool,
    pub offer_id: u64,
    pub offer_flags: u8,
    pub open_label: MingaBytes,
    pub open_key: MingaBytes,
    pub actions_key: MingaBytes,
}

/// The visible signature help. Its signatures are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSignatureHelp {
    pub anchor_row: u16,
    pub anchor_col: u16,
    pub active_signature: u8,
    pub active_parameter: u8,
    pub signature_count: usize,
}

/// One signature, or one of its parameters when `parameter_count` is unused.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaSignature {
    pub label: MingaBytes,
    pub documentation: MingaBytes,
    pub parameter_count: usize,
}

/// The visible float popup, in cells. Its lines are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaFloatPopup {
    pub width: u16,
    pub height: u16,
    pub title: MingaBytes,
    pub line_count: usize,
}

fn rich_lines(chrome: &Chrome, source: u8) -> Option<&[Line]> {
    match source {
        MINGA_RICH_LINES_HOVER => Some(&chrome.hover()?.popup.lines),
        MINGA_RICH_LINES_COMPLETION => Some(&chrome.completion()?.documentation),
        MINGA_RICH_LINES_COMPLETION_SELECTION => {
            Some(&chrome.completion_selection()?.documentation)
        }
        _ => None,
    }
}

fn line_type(line_type: LineType) -> u8 {
    match line_type {
        LineType::Text => 0,
        LineType::Code => 1,
        LineType::CodeHeader => 2,
        LineType::Header => 3,
        LineType::Blockquote => 4,
        LineType::ListItem => 5,
        LineType::Rule => 6,
        LineType::Empty => 7,
    }
}

fn segment(segment: &Segment) -> MingaRichSegment {
    let plain = |style: u8| MingaRichSegment {
        style,
        text: bytes(&segment.text),
        ..MingaRichSegment::default()
    };
    match segment.style {
        SegmentStyle::Plain => plain(0),
        SegmentStyle::Bold => plain(1),
        SegmentStyle::Italic => plain(2),
        SegmentStyle::BoldItalic => plain(3),
        SegmentStyle::Code => plain(4),
        SegmentStyle::CodeBlock => plain(5),
        SegmentStyle::CodeContent => plain(6),
        SegmentStyle::Header1 => plain(7),
        SegmentStyle::Header2 => plain(8),
        SegmentStyle::Header3 => plain(9),
        SegmentStyle::Blockquote => plain(10),
        SegmentStyle::ListBullet => plain(11),
        SegmentStyle::Rule => plain(12),
        SegmentStyle::Syntax {
            rgb,
            bold,
            italic,
            underline,
        } => MingaRichSegment {
            rgb,
            flags: u8::from(bold) | u8::from(italic) << 1 | u8::from(underline) << 2,
            ..plain(13)
        },
        SegmentStyle::Link { link_id, selected } => MingaRichSegment {
            link_id,
            ..plain(if selected { 15 } else { 14 })
        },
    }
}

// --- Completion ---

/// Writes the open completion. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_completion(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaCompletion,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let held = c.completion()?;
            let completion = &held.completion;
            Some(MingaCompletion {
                anchor_row: completion.cursor_row,
                anchor_col: completion.cursor_col,
                selected_offset: completion.selected_offset,
                selected_item_id: bytes(&completion.selected_item_id),
                total_count: completion.total_count,
                matched_count: completion.matched_count,
                incomplete: completion.incomplete,
                generation: completion.generation,
                item_count: completion.items.len(),
                documentation_line_count: held.documentation.len(),
            })
        })
    }
}

/// Writes completion item `index`. Returns false when there is no such item.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_completion_item(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaCompletionItem,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let item = c.completion()?.completion.items.get(index)?;
            Some(MingaCompletionItem {
                kind: item.kind.to_wire(),
                label: bytes(&item.label),
                detail: bytes(&item.detail),
                id: bytes(&item.id),
                source: bytes(&item.source),
                match_range_count: item.match_ranges.len(),
            })
        })
    }
}

/// Writes match range `index` of item `item`. Returns false when there is no such range.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_completion_item_match_range(
    snapshot: *const MingaChromeSnapshot,
    item: usize,
    index: usize,
    out: *mut MingaCompletionMatchRange,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let range = c
                .completion()?
                .completion
                .items
                .get(item)?
                .match_ranges
                .get(index)?;
            Some(MingaCompletionMatchRange {
                start: range.start,
                length: range.length,
            })
        })
    }
}

/// Whether both hold the completion of the very same `gui_completion` command; a selection merged into it since does not count. A NULL `previous` stands for the empty chrome before any frame.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_completion(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_completion_command) }
}

/// Writes the `gui_completion_selection` sent since the last completion command. Returns false when none was.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_completion_selection(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaCompletionSelection,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let selection = c.completion_selection()?;
            Some(MingaCompletionSelection {
                generation: selection.generation,
                selected_item_id: bytes(&selection.selected_item_id),
                documentation_line_count: selection.documentation.len(),
            })
        })
    }
}

/// Whether both hold the very `gui_completion_selection` one frame sent. A NULL `previous` stands for the empty chrome before any frame.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_completion_selection(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        same(
            snapshot,
            previous,
            Chrome::same_completion_selection_command,
        )
    }
}

// --- Styled documentation lines ---

/// Writes line `index` of the lines `source` names (`MINGA_RICH_LINES_*`). Returns false when there is no such line.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_rich_line(
    snapshot: *const MingaChromeSnapshot,
    source: u8,
    index: usize,
    out: *mut MingaRichLine,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let line = rich_lines(c, source)?.get(index)?;
            Some(MingaRichLine {
                line_type: line_type(line.line_type),
                segment_count: line.segments.len(),
            })
        })
    }
}

/// Writes segment `index` of line `line` of the lines `source` names. Returns false when there is no such segment.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_rich_segment(
    snapshot: *const MingaChromeSnapshot,
    source: u8,
    line: usize,
    index: usize,
    out: *mut MingaRichSegment,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            rich_lines(c, source)?
                .get(line)?
                .segments
                .get(index)
                .map(segment)
        })
    }
}

// --- Hover ---

/// Writes the visible hover popup and its offer. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_hover(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaHoverPopup,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let hover = c.hover()?;
            let popup = &hover.popup;
            let offer = hover.offer.as_ref();
            Some(MingaHoverPopup {
                anchor_row: popup.anchor_row,
                anchor_col: popup.anchor_col,
                focused: popup.focused,
                scroll_offset: popup.scroll_offset,
                line_count: popup.lines.len(),
                has_offer: offer.is_some(),
                offer_id: offer.map_or(0, |o| o.offer_id),
                offer_flags: offer.map_or(0, |o| o.flags),
                open_label: offer.map_or(NO_BYTES, |o| bytes(&o.open_label)),
                open_key: offer.map_or(NO_BYTES, |o| bytes(&o.open_key)),
                actions_key: offer.map_or(NO_BYTES, |o| bytes(&o.actions_key)),
            })
        })
    }
}

/// Whether both hold the very hover one frame committed, its offer included. A NULL `previous` stands for the empty chrome before any frame.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_hover(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_hover_command) }
}

// --- Signature help ---

/// Writes the visible signature help. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_signature_help(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaSignatureHelp,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let help = c.signature_help()?;
            Some(MingaSignatureHelp {
                anchor_row: help.anchor_row,
                anchor_col: help.anchor_col,
                active_signature: help.active_signature,
                active_parameter: help.active_parameter,
                signature_count: help.signatures.len(),
            })
        })
    }
}

/// Writes signature `index`. Returns false when there is no such signature.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_signature(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaSignature,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let signature = c.signature_help()?.signatures.get(index)?;
            Some(MingaSignature {
                label: bytes(&signature.label),
                documentation: bytes(&signature.documentation),
                parameter_count: signature.parameters.len(),
            })
        })
    }
}

/// Writes parameter `index` of signature `signature`, with `parameter_count` 0. Returns false when there is no such parameter.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_signature_parameter(
    snapshot: *const MingaChromeSnapshot,
    signature: usize,
    index: usize,
    out: *mut MingaSignature,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let parameter = c
                .signature_help()?
                .signatures
                .get(signature)?
                .parameters
                .get(index)?;
            Some(MingaSignature {
                label: bytes(&parameter.label),
                documentation: bytes(&parameter.documentation),
                parameter_count: 0,
            })
        })
    }
}

/// Whether both hold the very signature help one frame committed. A NULL `previous` stands for the empty chrome before any frame.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_signature_help(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_signature_help_command) }
}

// --- Float popup ---

/// Writes the visible float popup. Returns false while it is hidden.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_float_popup(
    snapshot: *const MingaChromeSnapshot,
    out: *mut MingaFloatPopup,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            let popup = c.float_popup()?;
            Some(MingaFloatPopup {
                width: popup.width,
                height: popup.height,
                title: bytes(&popup.title),
                line_count: popup.lines.len(),
            })
        })
    }
}

/// Writes float popup line `index`. Returns false when there is no such line.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_float_popup_line(
    snapshot: *const MingaChromeSnapshot,
    index: usize,
    out: *mut MingaBytes,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_into(snapshot, out, |c| {
            c.float_popup()?.lines.get(index).map(|line| bytes(line))
        })
    }
}

/// Whether both hold the very float popup one frame committed. A NULL `previous` stands for the empty chrome before any frame.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_chrome_snapshot_same_float_popup(
    snapshot: *const MingaChromeSnapshot,
    previous: *const MingaChromeSnapshot,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe { same(snapshot, previous, Chrome::same_float_popup_command) }
}
