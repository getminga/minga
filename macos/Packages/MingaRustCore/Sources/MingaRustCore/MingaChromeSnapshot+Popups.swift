import CMingaMacosCore
import Foundation

// The editor popups of a chrome snapshot: completion (0x73) with its selection (0xA6).
//
// Each property copies the committed command out of the snapshot into Swift values through the core's indexed child accessors, and is `nil` while the popup is hidden or no frame since the last keyframe sent it. `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again; the shell applies a popup only when it does not. Completion keeps the selection merged into it under the identity of its `gui_completion` command, and `completionSelection` with `hasSameCompletionSelection(as:)` is the selection as sent, landed or not, so the shell reconciles its local navigation preview with each selection once. `nil` for `previous` stands for the empty chrome before any frame.

extension MingaChromeSnapshot {
    private func richLines(source: UInt8, count: Int) -> [MingaRichLine] {
        (0..<count).compactMap { index in
            var line = CMingaMacosCore.MingaRichLine()
            guard minga_chrome_snapshot_rich_line(handle, source, index, &line) else { return nil }
            let segments = (0..<line.segment_count).compactMap { item -> MingaRichSegment? in
                var segment = CMingaMacosCore.MingaRichSegment()
                guard minga_chrome_snapshot_rich_segment(handle, source, index, item, &segment) else { return nil }
                return MingaRichSegment(
                    style: segment.style, rgb: segment.rgb, flags: segment.flags, linkID: segment.link_id,
                    text: MingaText.string(segment.text)
                )
            }
            return MingaRichLine(lineType: line.line_type, segments: segments)
        }
    }

    // MARK: Completion

    /// The open completion, with the selection merged into it since its command, or `nil` while it is hidden.
    public var completion: MingaCompletion? {
        var raw = CMingaMacosCore.MingaCompletion()
        guard minga_chrome_snapshot_completion(handle, &raw) else { return nil }
        let items = (0..<raw.item_count).compactMap { index -> MingaCompletionItem? in
            var item = CMingaMacosCore.MingaCompletionItem()
            guard minga_chrome_snapshot_completion_item(handle, index, &item) else { return nil }
            let ranges = (0..<item.match_range_count).compactMap { range -> MingaCompletionMatchRange? in
                var raw = CMingaMacosCore.MingaCompletionMatchRange()
                guard minga_chrome_snapshot_completion_item_match_range(handle, index, range, &raw) else { return nil }
                return MingaCompletionMatchRange(start: raw.start, length: raw.length)
            }
            return MingaCompletionItem(
                kind: item.kind, label: MingaText.string(item.label), detail: MingaText.string(item.detail),
                id: MingaText.string(item.id), source: MingaText.string(item.source), matchRanges: ranges
            )
        }
        return MingaCompletion(
            anchorRow: raw.anchor_row, anchorCol: raw.anchor_col, selectedOffset: raw.selected_offset,
            selectedItemID: MingaText.string(raw.selected_item_id), totalCount: raw.total_count,
            matchedCount: raw.matched_count, incomplete: raw.incomplete != 0, generation: raw.generation,
            items: items,
            documentation: richLines(source: UInt8(MINGA_RICH_LINES_COMPLETION), count: raw.documentation_line_count)
        )
    }

    /// Whether this snapshot holds the completion of the very `gui_completion` command `previous` holds; a selection merged into it since does not count.
    public func hasSameCompletion(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_completion(handle, previous?.handle)
    }

    /// The `gui_completion_selection` sent since the last completion command, as sent, whether or not it landed; `nil` when none was.
    public var completionSelection: MingaCompletionSelection? {
        var raw = CMingaMacosCore.MingaCompletionSelection()
        guard minga_chrome_snapshot_completion_selection(handle, &raw) else { return nil }
        return MingaCompletionSelection(
            generation: raw.generation, selectedItemID: MingaText.string(raw.selected_item_id),
            documentation: richLines(source: UInt8(MINGA_RICH_LINES_COMPLETION_SELECTION), count: raw.documentation_line_count)
        )
    }

    /// Whether this snapshot holds the very `gui_completion_selection` command `previous` holds.
    public func hasSameCompletionSelection(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_completion_selection(handle, previous?.handle)
    }
}

/// One styled run of documentation. `style` is the wire byte; `rgb` and `flags` (bit 0 bold, 1 italic, 2 underline) are set for style 13, `linkID` for styles 14 and 15, and are 0 otherwise.
public struct MingaRichSegment: Sendable, Equatable {
    public let style: UInt8
    public let rgb: UInt32
    public let flags: UInt8
    public let linkID: UInt16
    public let text: String
}

/// One styled documentation line; `lineType` is the wire byte.
public struct MingaRichLine: Sendable, Equatable {
    public let lineType: UInt8
    public let segments: [MingaRichSegment]
}

/// A matched run of a completion label.
public struct MingaCompletionMatchRange: Sendable, Equatable {
    public let start: UInt16
    public let length: UInt16
}

/// One completion item; `kind` is its `completion_kind` wire byte.
public struct MingaCompletionItem: Sendable, Equatable {
    public let kind: UInt8
    public let label: String
    public let detail: String
    public let id: String
    public let source: String
    public let matchRanges: [MingaCompletionMatchRange]
}

/// The open completion. `selectedItemID` is the command's, replaced by a selection merged since, and `documentation` is that selection's.
public struct MingaCompletion: Sendable, Equatable {
    public let anchorRow: UInt16
    public let anchorCol: UInt16
    public let selectedOffset: UInt16
    public let selectedItemID: String
    public let totalCount: UInt32
    public let matchedCount: UInt32
    public let incomplete: Bool
    public let generation: UInt32
    public let items: [MingaCompletionItem]
    public let documentation: [MingaRichLine]
}

/// A `gui_completion_selection` as sent.
public struct MingaCompletionSelection: Sendable, Equatable {
    public let generation: UInt32
    public let selectedItemID: String
    public let documentation: [MingaRichLine]
}
