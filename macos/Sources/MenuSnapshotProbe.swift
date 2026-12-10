import AppKit
import Foundation

package struct MenuItemSnapshot: Codable, Equatable {
    package let title: String
    package let action: String?
    package let keyEquivalent: String
    package let keyEquivalentModifierMask: UInt
    package let isEnabled: Bool
    package let isHidden: Bool
    package let children: [MenuItemSnapshot]
}

package enum MenuSnapshotProbe {
    package static let outputPathEnvironmentKey = "MINGA_MENU_SNAPSHOT_PATH"
    package static let connectedEnvironmentKey = "MINGA_MENU_SNAPSHOT_CONNECTED"

    @MainActor
    package static func capture(_ menu: NSMenu) -> [MenuItemSnapshot] {
        menu.update()
        return menu.items.map(capture)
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
    private static func capture(_ item: NSMenuItem) -> MenuItemSnapshot {
        item.submenu?.update()
        return MenuItemSnapshot(
            title: item.title,
            action: item.action.map(NSStringFromSelector),
            keyEquivalent: item.keyEquivalent,
            keyEquivalentModifierMask: item.keyEquivalentModifierMask.rawValue,
            isEnabled: item.isEnabled,
            isHidden: item.isHidden,
            children: item.submenu.map(capture) ?? []
        )
    }
}
