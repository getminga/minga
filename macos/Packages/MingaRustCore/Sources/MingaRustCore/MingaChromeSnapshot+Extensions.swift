import CMingaMacosCore
import Foundation

// The extension chrome of a chrome snapshot: extension overlays (0x9C) and extension panels (0x9D).
//
// Each command replaces every overlay or every panel, so each accessor copies the whole list out. Both are `nil` when no frame since the last keyframe sent them. Panels are held visible or not, as the BEAM sent them. `hasSame…(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again; `nil` for `previous` stands for the empty chrome before any frame. Extensions choose every string here, so the core holds each as sent and never refuses a frame for one that is not UTF-8. Identities (an extension's name, an overlay id, a panel id) read through `MingaText.string`, so one that is not UTF-8 reads as empty, as Swift's retired decoder read it. Display text reads through `MingaText.display`, which shows each invalid byte as U+FFFD. Extension runtime messages (0xA3) are not chrome: each is a `MingaCoreEffect.extensionRuntime` of the frame that carried it.

extension MingaChromeSnapshot {
    // MARK: Overlays

    /// The last extension overlay list since the last keyframe, in the BEAM's order, or `nil` when no frame since sent one.
    public var extensionOverlay: [MingaExtensionOverlayEntry]? {
        var raw = CMingaMacosCore.MingaExtensionOverlay()
        guard minga_chrome_snapshot_extension_overlay(handle, &raw) else { return nil }
        return (0..<raw.count).compactMap { index in
            var entry = CMingaMacosCore.MingaExtensionOverlayEntry()
            guard minga_chrome_snapshot_extension_overlay_entry(handle, index, &entry) else { return nil }
            return MingaExtensionOverlayEntry(
                extensionName: MingaText.string(entry.extension), overlayID: MingaText.string(entry.overlay_id),
                windowID: entry.window_id, row: entry.row, col: entry.col, shape: entry.shape,
                fg: entry.fg, opacity: entry.opacity, content: MingaText.display(entry.content)
            )
        }
    }

    /// Whether this snapshot holds the very extension overlay list `previous` holds.
    public func hasSameExtensionOverlay(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_extension_overlay(handle, previous?.handle)
    }

    // MARK: Panels

    /// The last extension panel list since the last keyframe, visible or not, in the BEAM's order, or `nil` when no frame since sent one.
    public var extensionPanels: [MingaExtensionPanel]? {
        var raw = CMingaMacosCore.MingaExtensionPanels()
        guard minga_chrome_snapshot_extension_panels(handle, &raw) else { return nil }
        return (0..<raw.count).compactMap { index in
            var panel = CMingaMacosCore.MingaExtensionPanel()
            guard minga_chrome_snapshot_extension_panel(handle, index, &panel) else { return nil }
            let blocks: [MingaExtensionPanelBlock] = (0..<panel.block_count).compactMap { block in
                var header = CMingaMacosCore.MingaExtensionPanelBlock()
                guard minga_chrome_snapshot_extension_panel_block(handle, index, block, &header) else { return nil }
                return extensionPanelBlock(header, panel: index, block: block)
            }
            return MingaExtensionPanel(
                extensionName: MingaText.string(panel.extension), panelID: MingaText.string(panel.panel_id),
                title: MingaText.display(panel.title), position: panel.position, sizeType: panel.size_type,
                sizeValue: panel.size_value, visible: panel.visible != 0, blocks: blocks
            )
        }
    }

    /// Whether this snapshot holds the very extension panel list `previous` holds.
    public func hasSameExtensionPanels(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_extension_panels(handle, previous?.handle)
    }

    /// One block read out of the snapshot by its kind. A kind this build does not know reads as `.unknown`, as content the BEAM could not map does.
    private func extensionPanelBlock(_ header: CMingaMacosCore.MingaExtensionPanelBlock, panel: Int, block: Int) -> MingaExtensionPanelBlock {
        switch header.kind {
        case 0:
            return .text(MingaText.display(header.text))
        case 1:
            return .styledText((0..<header.item_count).compactMap { run in
                var raw = CMingaMacosCore.MingaExtensionStyledRun()
                guard minga_chrome_snapshot_extension_panel_styled_run(handle, panel, block, run, &raw) else { return nil }
                return MingaExtensionStyledRun(text: MingaText.display(raw.text), fg: raw.fg, bold: raw.bold != 0, italic: raw.italic != 0)
            })
        case 2:
            let columnCount = header.item_count
            let columns: [String] = (0..<columnCount).map { column in
                var cell = CMingaMacosCore.MingaBytes()
                guard minga_chrome_snapshot_extension_panel_table_column(handle, panel, block, column, &cell) else { return "" }
                return MingaText.display(cell)
            }
            let rows: [[String]] = (0..<Int(header.row_count)).map { row in
                (0..<columnCount).map { column in
                    var cell = CMingaMacosCore.MingaBytes()
                    guard minga_chrome_snapshot_extension_panel_table_cell(handle, panel, block, row * columnCount + column, &cell) else { return "" }
                    return MingaText.display(cell)
                }
            }
            return .table(columns: columns, rows: rows, selected: header.selected)
        case 3:
            return .keyValue((0..<header.item_count).compactMap { pair in
                var raw = CMingaMacosCore.MingaExtensionKeyValue()
                guard minga_chrome_snapshot_extension_panel_key_value(handle, panel, block, pair, &raw) else { return nil }
                return MingaExtensionKeyValue(key: MingaText.display(raw.key), value: MingaText.display(raw.value))
            })
        case 4:
            return .separator
        case 5:
            return .progress(label: MingaText.display(header.text), percent: header.percent)
        case 6:
            return .tree(nodeCount: header.item_count)
        default:
            return .unknown
        }
    }
}

/// One extension overlay. `shape` is the wire byte (0 cursor, 1 cursor with label, 2 label, 3 indicator); `fg` is 0xRRGGBB.
public struct MingaExtensionOverlayEntry: Sendable, Equatable {
    public let extensionName: String
    public let overlayID: String
    public let windowID: UInt16
    public let row: UInt16
    public let col: UInt16
    public let shape: UInt8
    public let fg: UInt32
    public let opacity: UInt8
    public let content: String
}

/// One extension panel. `position` is the wire byte (0 bottom, 1 right, 2 floating); `sizeType` is 0 for a percentage and 1 for lines.
public struct MingaExtensionPanel: Sendable, Equatable {
    public let extensionName: String
    public let panelID: String
    public let title: String
    public let position: UInt8
    public let sizeType: UInt8
    public let sizeValue: UInt8
    public let visible: Bool
    public let blocks: [MingaExtensionPanelBlock]
}

/// One block of panel content.
public enum MingaExtensionPanelBlock: Sendable, Equatable {
    case text(String)
    case styledText([MingaExtensionStyledRun])
    /// `rows` each hold one cell per column; `selected` is 0xFFFF for none.
    case table(columns: [String], rows: [[String]], selected: UInt16)
    case keyValue([MingaExtensionKeyValue])
    case separator
    /// `percent` is hundredths of the fraction done, so 42 is 0.42.
    case progress(label: String, percent: UInt16)
    /// A tree of `nodeCount` nodes, whose content the core holds but does not expose.
    case tree(nodeCount: Int)
    /// Content the BEAM could not map, or a block kind this build does not know.
    case unknown
}

/// One styled run; `fg` is 0xRRGGBB.
public struct MingaExtensionStyledRun: Sendable, Equatable {
    public let text: String
    public let fg: UInt32
    public let bold: Bool
    public let italic: Bool
}

/// One key-value pair.
public struct MingaExtensionKeyValue: Sendable, Equatable {
    public let key: String
    public let value: String
}
