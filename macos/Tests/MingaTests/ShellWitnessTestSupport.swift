import Foundation
import MingaCore
import MingaProtocol
@testable import MingaUI

/// A committed extension panel Swift stages gives frame tests a shell update independent of the editor and overlays. Its position is one no edge draws, so it never changes the layout. The menu bar was this witness until the shared Rust core took it; the extension panel is the witness until the core takes that too (#5824).
extension RenderCommand {
    static func shellWitness(_ labels: [String]) -> RenderCommand {
        .guiExtensionPanel(shellWitnessPanels(labels))
    }

    static func shellWitnessPanels(_ labels: [String]) -> [Wire.ExtensionPanelEntry] {
        labels.enumerated().map { index, label in
            Wire.ExtensionPanelEntry(
                extensionName: "shell-witness", panelID: "\(index)", title: label,
                position: 0xFF, sizeType: 0, sizeValue: 0, visible: true, blocks: []
            )
        }
    }

    /// Native menu items naming `labels`, for tests that watch the menu the shell probe draws.
    static func shellWitnessItems(_ labels: [String]) -> [Wire.MenuBarItem] {
        labels.enumerated().map { index, label in
            Wire.MenuBarItem(path: "f \(index)", label: label, kind: 0, command: "file_switcher")
        }
    }
}

extension CoreFrameHarness {
    /// The native menu naming `labels`, as core-only bytes: the core commits it and the shell probe draws it.
    static func shellWitnessMenu(_ labels: [String]) -> Data {
        menuBar(RenderCommand.shellWitnessItems(labels))
    }
}

extension ExtensionPanelState {
    var shellWitnessLabels: [String] { panels.map(\.title) }
}

extension MenuBarState {
    var shellWitnessLabels: [String] { items.map(\.label) }
}
