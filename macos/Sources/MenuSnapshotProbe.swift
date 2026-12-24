import AppKit
import Foundation
import MingaUI
import os

package struct MenuItemSnapshot: Codable, Equatable {
    package let title: String
    package let action: String?
    package let keyEquivalent: String
    package let keyEquivalentModifierMask: UInt
    package let isEnabled: Bool
    package let isHidden: Bool
    package let sentAction: String?
    package let children: [MenuItemSnapshot]
}

package enum MenuSnapshotProbe {
    package static let outputPathEnvironmentKey = "MINGA_MENU_SNAPSHOT_PATH"
    package static let connectedEnvironmentKey = "MINGA_MENU_SNAPSHOT_CONNECTED"

    /// Titles of desktop command menu items whose outbound action is probed during capture.
    private static let probedTitles: Set<String> = [
        "Find a File…",
        "Command Palette",
        "New Buffer",
        "New Project",
        "Open…",
        "Toggle File Tree",
        "Review Minga's Edits"
    ]

    private static let lastSentAction = OSAllocatedUnfairLock<String?>(initialState: nil)

    nonisolated package static func record(_ action: OutboundAction) {
        let label: String
        switch action {
        case .executeCommand(let name):
            label = "executeCommand:\(name)"
        case .togglePanel(let panel):
            label = "togglePanel:\(panel)"
        default:
            label = String(describing: action)
        }
        lastSentAction.withLock { $0 = label }
    }

    @MainActor
    package static func capture(_ menu: NSMenu) -> [MenuItemSnapshot] {
        menu.update()
        return menu.items.enumerated().map { index, item in
            capture(item, in: menu, at: index)
        }
    }

    @MainActor
    package static func writeMainMenu(to path: String) throws {
        guard let mainMenu = NSApp.mainMenu else {
            throw CocoaError(.fileWriteUnknown)
        }
        let data = try JSONEncoder().encode(capture(mainMenu))
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    @MainActor
    private static func capture(_ item: NSMenuItem, in menu: NSMenu, at index: Int) -> MenuItemSnapshot {
        item.submenu?.update()
        var sentAction: String?
        if item.isEnabled, item.submenu == nil, probedTitles.contains(item.title) {
            lastSentAction.withLock { $0 = nil }
            menu.performActionForItem(at: index)
            sentAction = lastSentAction.withLock { $0 }
            lastSentAction.withLock { $0 = nil }
        }
        return MenuItemSnapshot(
            title: item.title,
            action: item.action.map(NSStringFromSelector),
            keyEquivalent: item.keyEquivalent,
            keyEquivalentModifierMask: item.keyEquivalentModifierMask.rawValue,
            isEnabled: item.isEnabled,
            isHidden: item.isHidden,
            sentAction: sentAction,
            children: item.submenu.map(capture) ?? []
        )
    }
}
