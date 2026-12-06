import SwiftUI
import MingaProtocol
import MingaUI

/// Declares the leader mirror in the menu bar. Search, Code and Git appear once the BEAM has sent their items.
///
/// Like `MingaMenuCommands`, it reads the app state in its body, so SwiftUI re-runs it when the items or the
/// connection change.
struct LeaderMenuCommands: Commands {
    let appState: AppState

    private var state: MenuBarState { appState.gui.menuBarState }
    private var connected: Bool { appState.encoder != nil && !appState.gui.localEditorRecoveryPaused }

    var body: some Commands {
        let acquired = appState.menuInput.capture()
        CommandGroup(after: .appInfo) { items(.app, acquired: acquired) }
        CommandGroup(after: .saveItem) { items(.file, acquired: acquired) }
        CommandGroup(after: .toolbar) { items(.view, acquired: acquired) }
        CommandGroup(after: .windowArrangement) { items(.window, acquired: acquired) }
        CommandGroup(after: .help) { items(.help, acquired: acquired) }
        if state.showsMenu(.search) { CommandMenu(state.title(.search, fallback: "Search")) { items(.search, acquired: acquired) } }
        if state.showsMenu(.code) { CommandMenu(state.title(.code, fallback: "Code")) { items(.code, acquired: acquired) } }
        if state.showsMenu(.git) { CommandMenu(state.title(.git, fallback: "Git")) { items(.git, acquired: acquired) } }
    }

    private func items(_ host: LeaderMenu.Host, acquired: NativeMenuInputFence.Action) -> LeaderMenuItems {
        let nodes = state.nodes(host)
        return LeaderMenuItems(nodes: nodes, startsWithDivider: host.joinsSystemMenu && !nodes.isEmpty,
                               connected: connected) { command in
            appState.sendMenuAction(.executeCommand(name: command), acquired: acquired)
        }
    }
}
