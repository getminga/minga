import CMingaMacosCore
import Foundation

// Popover card surfaces (`gui_popover_card`, 0xBC): hover (128), signature help (129), float popup (130), and extension panels (131).
extension MingaChromeSnapshot {
    /// The committed visible popover card matching `(surfaceID, cardID)`, or `nil` when hidden.
    public func popoverCard(for surfaceID: UInt8, cardID: UInt64 = 0) -> MingaPopoverCard? {
        var raw = CMingaMacosCore.MingaPopoverCard()
        guard minga_chrome_snapshot_popover_card(handle, surfaceID, cardID, &raw) else { return nil }
        return readPopoverCard(raw)
    }

    /// All committed visible popover cards for `surfaceID`, ordered by ascending `cardID`.
    public func popoverCards(for surfaceID: UInt8) -> [MingaPopoverCard] {
        let count = minga_chrome_snapshot_popover_card_count(handle, surfaceID)
        return (0..<count).compactMap { index in
            var raw = CMingaMacosCore.MingaPopoverCard()
            guard minga_chrome_snapshot_popover_card_at(handle, surfaceID, index, &raw) else { return nil }
            return readPopoverCard(raw)
        }
    }

    /// Whether this snapshot holds the very popover card command `previous` holds for `(surfaceID, cardID)`.
    public func hasSamePopoverCard(for surfaceID: UInt8, cardID: UInt64 = 0, as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_popover_card(handle, previous?.handle, surfaceID, cardID)
    }

    /// Whether this snapshot holds the exact same sequence of popover card commands `previous` holds for `surfaceID`.
    public func hasSamePopoverCards(for surfaceID: UInt8, as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_popover_cards(handle, previous?.handle, surfaceID)
    }

    private func readPopoverCard(_ raw: CMingaMacosCore.MingaPopoverCard) -> MingaPopoverCard {
        let surfaceID = raw.surface_id
        let cardID = raw.card_id
        let actions: [MingaPopoverAction] = (0..<raw.action_count).compactMap { index in
            var act = CMingaMacosCore.MingaPopoverAction()
            guard minga_chrome_snapshot_popover_card_action(handle, surfaceID, cardID, index, &act) else { return nil }
            let actionIDBytes = UnsafeBufferPointer(start: act.action_id.ptr, count: act.action_id.len)
            return MingaPopoverAction(
                actionID: String(validating: actionIDBytes, as: UTF8.self) ?? "",
                label: MingaText.display(act.label),
                key: MingaText.display(act.key),
                accessibilityLabel: MingaText.display(act.accessibility_label),
                tone: act.tone,
                payload: MingaPopoverAction.Payload(act)
            )
        }
        let blocks: [MingaPopoverBlock] = (0..<raw.block_count).compactMap { blockIndex in
            var blk = CMingaMacosCore.MingaPopoverBlock()
            guard minga_chrome_snapshot_popover_card_block(handle, surfaceID, cardID, blockIndex, &blk) else { return nil }
            let spans: [MingaPopoverSpan] = (0..<blk.span_count).compactMap { spanIndex in
                var sp = CMingaMacosCore.MingaPopoverSpan()
                guard minga_chrome_snapshot_popover_card_span(handle, surfaceID, cardID, blockIndex, spanIndex, &sp) else { return nil }
                return MingaPopoverSpan(
                    tone: sp.tone, flags: sp.flags, linkID: sp.link_id,
                    text: MingaText.display(sp.text)
                )
            }
            let cells: [String] = (0..<blk.cell_count).compactMap { cellIndex in
                var cell = CMingaMacosCore.MingaBytes()
                guard minga_chrome_snapshot_popover_card_cell(handle, surfaceID, cardID, blockIndex, cellIndex, &cell) else { return nil }
                return MingaText.display(cell)
            }
            return MingaPopoverBlock(
                kind: blk.kind, tone: blk.tone, flags: blk.flags, level: blk.level,
                value: blk.value, id: blk.id,
                label: MingaText.display(blk.label),
                text: MingaText.display(blk.text),
                spans: spans, cells: cells
            )
        }
        return MingaPopoverCard(
            surfaceID: surfaceID, cardID: cardID, offer: raw.offer,
            placement: raw.placement, sizeHint: raw.size_hint,
            extentKind: raw.extent_kind, extentValue: raw.extent_value,
            anchorRow: raw.anchor_row, anchorCol: raw.anchor_col,
            focused: raw.focused != 0, flags: raw.flags,
            scrollOffset: raw.scroll_offset,
            title: MingaText.display(raw.title),
            subtitle: MingaText.display(raw.subtitle),
            badge: MingaText.display(raw.badge),
            chromeAnchor: raw.chrome_anchor,
            actions: actions, blocks: blocks
        )
    }
}

/// One committed popover card surface read from `MingaChromeSnapshot`.
public struct MingaPopoverCard: Sendable, Equatable {
    public let surfaceID: UInt8
    public let cardID: UInt64
    public let offer: UInt64
    public let placement: UInt8
    public let sizeHint: UInt8
    public let extentKind: UInt8
    public let extentValue: UInt16
    public let anchorRow: UInt16
    public let anchorCol: UInt16
    public let focused: Bool
    public let flags: UInt8
    public let scrollOffset: UInt16
    public let title: String
    public let subtitle: String
    public let badge: String
    public let chromeAnchor: UInt8
    public let actions: [MingaPopoverAction]
    public let blocks: [MingaPopoverBlock]
}

/// One footer or header action on a popover card.
public struct MingaPopoverAction: Sendable, Equatable {
    /// The captured input of a declared footer action, including an empty payload.
    public struct Payload: Sendable, Equatable {
        public let rowID: UInt64
        public let auxID: UInt64
        public let bytes: Data

        fileprivate init?(_ raw: CMingaMacosCore.MingaPopoverAction) {
            guard raw.has_payload else { return nil }
            rowID = raw.payload_row_id
            auxID = raw.payload_aux_id
            bytes = Data(UnsafeBufferPointer(start: raw.payload.ptr, count: raw.payload.len))
        }
    }

    public let actionID: String
    public let label: String
    public let key: String
    public let accessibilityLabel: String
    public let tone: UInt8
    public let payload: Payload?
}

/// One content block inside a popover card body.
public struct MingaPopoverBlock: Sendable, Equatable {
    public let kind: UInt8
    public let tone: UInt8
    public let flags: UInt8
    public let level: UInt8
    public let value: UInt16
    public let id: UInt64
    public let label: String
    public let text: String
    public let spans: [MingaPopoverSpan]
    public let cells: [String]
}

/// One styled inline span inside a popover block.
public struct MingaPopoverSpan: Sendable, Equatable {
    public let tone: UInt8
    public let flags: UInt8
    public let linkID: UInt64
    public let text: String
}
