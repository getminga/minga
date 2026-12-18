import CMingaMacosCore
import Foundation

// The editor popups of a chrome snapshot: completion (0x73) with its selection (0xA6), the hover popup (0x81) with its offer (0x96), signature help (0x82) and the float popup (0x83).
//
// Each property copies the committed command out of the snapshot into Swift values through the core's indexed child accessors, and is `nil` while the popup is hidden or no frame since the last keyframe sent it. `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again; the shell applies a popup only when it does not. Completion keeps the selection merged into it under the identity of its `gui_completion` command, and `completionSelection` with `hasSameCompletionSelection(as:)` is the selection as sent, landed or not, so the shell reconciles its local navigation preview with each selection once. The hover holds the offer the core paired with it. `nil` for `previous` stands for the empty chrome before any frame.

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

    // MARK: Hover

    /// The visible hover popup with the offer the core paired with it, or `nil` while it is hidden.
    public var hover: MingaHoverPopup? {
        var raw = CMingaMacosCore.MingaHoverPopup()
        guard minga_chrome_snapshot_hover(handle, &raw) else { return nil }
        let offer = raw.has_offer
            ? MingaHoverOffer(
                id: raw.offer_id, flags: raw.offer_flags, openLabel: MingaText.string(raw.open_label),
                openKey: MingaText.string(raw.open_key), actionsKey: MingaText.string(raw.actions_key)
            )
            : nil
        return MingaHoverPopup(
            anchorRow: raw.anchor_row, anchorCol: raw.anchor_col, focused: raw.focused != 0,
            scrollOffset: raw.scroll_offset,
            lines: richLines(source: UInt8(MINGA_RICH_LINES_HOVER), count: raw.line_count), offer: offer
        )
    }

    /// Whether this snapshot holds the very hover `previous` holds, its offer included.
    public func hasSameHover(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_hover(handle, previous?.handle)
    }

    // MARK: Signature help

    /// The visible signature help, or `nil` while it is hidden.
    public var signatureHelp: MingaSignatureHelp? {
        var raw = CMingaMacosCore.MingaSignatureHelp()
        guard minga_chrome_snapshot_signature_help(handle, &raw) else { return nil }
        let signatures = (0..<raw.signature_count).compactMap { index -> MingaSignature? in
            var signature = CMingaMacosCore.MingaSignature()
            guard minga_chrome_snapshot_signature(handle, index, &signature) else { return nil }
            let parameters = (0..<signature.parameter_count).compactMap { item -> MingaSignatureParameter? in
                var parameter = CMingaMacosCore.MingaSignature()
                guard minga_chrome_snapshot_signature_parameter(handle, index, item, &parameter) else { return nil }
                return MingaSignatureParameter(label: MingaText.string(parameter.label), documentation: MingaText.string(parameter.documentation))
            }
            return MingaSignature(
                label: MingaText.string(signature.label), documentation: MingaText.string(signature.documentation),
                parameters: parameters
            )
        }
        return MingaSignatureHelp(
            anchorRow: raw.anchor_row, anchorCol: raw.anchor_col, activeSignature: raw.active_signature,
            activeParameter: raw.active_parameter, signatures: signatures
        )
    }

    /// Whether this snapshot holds the very signature help `previous` holds.
    public func hasSameSignatureHelp(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_signature_help(handle, previous?.handle)
    }

    // MARK: Float popup

    /// The visible float popup, or `nil` while it is hidden.
    public var floatPopup: MingaFloatPopup? {
        var raw = CMingaMacosCore.MingaFloatPopup()
        guard minga_chrome_snapshot_float_popup(handle, &raw) else { return nil }
        let lines = (0..<raw.line_count).compactMap { index -> String? in
            var line = CMingaMacosCore.MingaBytes()
            guard minga_chrome_snapshot_float_popup_line(handle, index, &line) else { return nil }
            return MingaText.string(line)
        }
        return MingaFloatPopup(width: raw.width, height: raw.height, title: MingaText.string(raw.title), lines: lines)
    }

    /// Whether this snapshot holds the very float popup `previous` holds.
    public func hasSameFloatPopup(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_float_popup(handle, previous?.handle)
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

/// The offer a hover footer shows. `flags`: 0x01 Actions, 0x02 Focus, 0x04 Copy, 0x08 Close, 0x10 links navigate.
public struct MingaHoverOffer: Sendable, Equatable {
    public let id: UInt64
    public let flags: UInt8
    public let openLabel: String
    public let openKey: String
    public let actionsKey: String
}

/// The visible hover popup and its offer.
public struct MingaHoverPopup: Sendable, Equatable {
    public let anchorRow: UInt16
    public let anchorCol: UInt16
    public let focused: Bool
    public let scrollOffset: UInt16
    public let lines: [MingaRichLine]
    public let offer: MingaHoverOffer?
}

/// One parameter of a signature.
public struct MingaSignatureParameter: Sendable, Equatable {
    public let label: String
    public let documentation: String
}

/// One function signature.
public struct MingaSignature: Sendable, Equatable {
    public let label: String
    public let documentation: String
    public let parameters: [MingaSignatureParameter]
}

/// The visible signature help.
public struct MingaSignatureHelp: Sendable, Equatable {
    public let anchorRow: UInt16
    public let anchorCol: UInt16
    public let activeSignature: UInt8
    public let activeParameter: UInt8
    public let signatures: [MingaSignature]
}

/// The visible float popup, in cells.
public struct MingaFloatPopup: Sendable, Equatable {
    public let width: UInt16
    public let height: UInt16
    public let title: String
    public let lines: [String]
}
