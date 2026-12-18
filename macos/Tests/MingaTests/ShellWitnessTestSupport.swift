import Foundation
import MingaCore
import MingaProtocol
@testable import MingaUI

/// The native menu gives frame tests a shell update independent of the editor and overlays: the core commits it, Swift applies it to `MenuBarState` at publication, and nothing in the window draws it. It is the core's, so it goes in as core-only bytes (`coreOnly:` or `rawTail:`), and a frame test without the core has no shell witness. An undrawn extension panel was this witness until the core took extension panels (#5824).
extension RenderCommand {
    /// Native menu items naming `labels`.
    static func shellWitnessItems(_ labels: [String]) -> [Wire.MenuBarItem] {
        labels.enumerated().map { index, label in
            Wire.MenuBarItem(path: "f \(index)", label: label, kind: 0, command: "file_switcher")
        }
    }
}

extension CoreFrameHarness {
    /// The native menu naming `labels`, as core-only bytes.
    static func shellWitnessMenu(_ labels: [String]) -> Data {
        menuBar(RenderCommand.shellWitnessItems(labels))
    }
}

extension MenuBarState {
    var shellWitnessLabels: [String] { items.map(\.label) }
}
