import AppKit
import Foundation
import MingaUI
import SwiftUI

/// Observable state shared between the app delegate and views.
@MainActor
@Observable
package final class AppState {
    package var windowTitle: String = "Minga"
    package var editorNSView: EditorNSView?
    /// Whether the theme is dark (luminance < 0.5). Drives traffic-light appearance.
    package var windowBgIsDark: Bool = true
    /// Whether the window is currently in macOS full-screen mode.
    package var isFullScreen: Bool = false
    package var nativeTitleBar: NativeTitleBarGeometry = .standard
    /// Native startup presentation. A committed editor replaces it.
    package var startup: StartupPresentation? = .starting
    package var startupOutput: StartupOutput?
    package let startupEditing = StartupEditing()
    package var compilingExtension: String?
    package var hasReceivedFirstFrame: Bool { startup == nil }
    /// All GUI chrome sub-states in a single container.
    package let gui: GUIState
    /// Protocol encoder for sending gui_action events from SwiftUI chrome.
    package var encoder: OutboundActionEncoding?

    /// Whether native restoration is isolated from the shared AppKit preference domain.
    package let usesDevelopmentProfile: Bool
    package let editorWindowFrame: ProfileEditorWindowFrame?

    package init(applicationEnvironment: [String: String]? = nil) {
        let environment = applicationEnvironment ?? [:]
#if DEBUG
        let usesDevelopmentProfile = environment["MINGA_DEV_PROFILE"] != nil
#else
        let usesDevelopmentProfile = false
#endif
        self.usesDevelopmentProfile = usesDevelopmentProfile
        let stateDirectory: URL? = if usesDevelopmentProfile,
                                      let path = environment["XDG_STATE_HOME"], path.hasPrefix("/") {
            URL(fileURLWithPath: path, isDirectory: true)
        } else {
            nil
        }
        editorWindowFrame = stateDirectory.map(ProfileEditorWindowFrame.init(stateDirectory:))
        gui = GUIState()
    }
}

/// Keeps window geometry in the launcher-owned state directory, never in AppKit defaults.
@MainActor
package struct ProfileEditorWindowFrame {
    private let url: URL

    package init(stateDirectory: URL) {
        url = stateDirectory.appendingPathComponent("macos-editor-window-frame")
    }

    package func restore(_ window: NSWindow) {
        if let saved = try? String(contentsOf: url, encoding: .utf8) {
            window.setFrame(from: saved)
        }
    }

    package func save(_ window: NSWindow) {
        do {
            try window.frameDescriptor.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            PortLogger.warn("Could not save editor window frame", privateDetail: error.localizedDescription)
        }
    }
}

package enum StartupPresentation {
    case starting
    case waiting
    case slow(canRetry: Bool)
    case waitingLonger(canRetry: Bool)
    case retrying
    case failed(message: String, canRetry: Bool)
}
