import CMingaMacosCore
import Foundation

// The extension chrome of a chrome snapshot: extension overlays (0x9C). Extension panels arrive as popover cards (`gui_popover_card`).
//
// Each command replaces every overlay, so the accessor copies the whole list out. It is `nil` when no frame since the last keyframe sent one. `hasSameExtensionOverlay(as:)` says whether this snapshot holds the very command `previous` holds, so no frame between them sent it again; `nil` for `previous` stands for the empty chrome before any frame. Extensions choose every string here, so the core holds each as sent and never refuses a frame for one that is not UTF-8. Identities (an extension's name, an overlay id) read through `MingaText.string`, so one that is not UTF-8 reads as empty, as Swift's retired decoder read it. Display text reads through `MingaText.display`, which shows each invalid byte as U+FFFD. Extension runtime messages (0xA3) are not chrome: each is a `MingaCoreEffect.extensionRuntime` of the frame that carried it.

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
