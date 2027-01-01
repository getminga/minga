import AppKit
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

/// A narrow window is a supported geometry (#3926). Every view in the Agent
/// workspace must be able to shrink below the window width; one rigid child
/// forces the whole window content wider and clips it on both sides.
@Suite("Agent workspace narrow layout")
@MainActor
struct AgentWorkspaceNarrowLayoutTests {
    private let narrowWindowWidth: CGFloat = 420

    @Test("The Agent workspace shell fits a 420 point window")
    func shellFitsNarrowWindow() {
        let gui = agentWorkspaceGUI()
        let root = ContentView(
            gui: gui,
            encoder: { nil },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            Color.clear
        }

        #expect(minimumWidth(root) <= narrowWindowWidth)
    }

    @Test("Each Agent pane element fits a 420 point window with the sidebar closed")
    func paneElementsFitNarrowWindow() {
        let pane = narrowWindowWidth
        let gui = agentWorkspaceGUI()
        let chat = gui.agentChatState

        #expect(minimumWidth(AgentChatControls(state: chat, sendAction: nil)) <= narrowWindowWidth)
        chat.model = "Claude (subscription):claude-haiku-4-5"
        #expect(minimumWidth(AgentChatControls(state: chat, sendAction: nil)) <= pane)
        chat.setWorkingFolder(AgentWorkingFolder(
            kind: .project,
            label: "Project · fix-6688-skill-completion",
            path: "/Users/jsmestad/code/self/minga-worktrees/fix-6688-skill-completion",
            canMove: true
        ))
        #expect(minimumWidth(AgentChatControls(state: chat, maxPopoverWidth: 260, sendAction: nil)) <= pane)
        #expect(minimumWidth(AgentWorkingFolderPopover(
            folder: AgentWorkingFolder(
                kind: .project,
                label: "Project · fix-6688-skill-completion",
                path: "/Users/jsmestad/code/self/minga-worktrees/fix-6688-skill-completion",
                canMove: true
            ),
            maxWidth: 260,
            onMoveToProject: {}
        )) <= 260)
        #expect(minimumWidth(SplitPaneHeaderView(kind: .agent(status: chat.status, title: chat.title), focused: chat.paneLabel == .focused)) <= pane)
        #expect(minimumWidth(AgentPromptView(state: chat, isInsertMode: true, sendAction: nil)) <= pane)
        #expect(minimumWidth(AgentChatView(state: chat, isInsertMode: true, sendAction: nil)) <= pane)
        #expect(minimumWidth(StructuredListView(state: gui.editTimelineListState, sendAction: nil, availableHeight: 24)) <= pane)
    }

    @Test("A narrow subagent row reserves full-width role and state before the assignment",
          arguments: ["Working", "Done", "Failed", "Stopped"])
    func subagentActivityKeepsRoleAndState(report: String) throws {
        let assignment = "Review the remote-host indicator at a narrow chat width and compare it with the other surfaces."
        let row = SubagentActivityRow(role: "Scout", summary: assignment, report: report, selected: false, activate: {})
        let recorder = AnatomyPartRecorder()
        let host = NSHostingView(rootView: row
            .environment(\.themeColors, PreviewFixtures.theme())
            .environment(\.anatomyPartRecorder, recorder))
        let width: CGFloat = 195
        host.frame = CGRect(x: 0, y: 0, width: width, height: 36)
        host.layoutSubtreeIfNeeded()

        let role = try #require(recorder.frames.first { $0.name == "subagentActivity.role" })
        let summary = try #require(recorder.frames.first { $0.name == "subagentActivity.summary" })
        let state = try #require(recorder.frames.first { $0.name == "subagentActivity.state" })
        let font = NSFont.systemFont(ofSize: Typography.Step.small.rawValue, weight: .semibold)
        #expect(role.frame.width >= (("Scout" as NSString).size(withAttributes: [.font: font]).width - 1))
        #expect(state.frame.width >= ((report as NSString).size(withAttributes: [.font: font]).width - 1))
        #expect(role.frame.maxX < summary.frame.minX)
        #expect(summary.frame.width < ((assignment as NSString).size(withAttributes: [.font: font]).width))
        #expect(state.frame.maxX <= width)
    }

    @Test("Mixed outcomes remain fully visible in the narrow activity row")
    func mixedSubagentOutcomesFitNarrowRow() throws {
        let exceptions = "1 failed · 1 stopped"
        let row = SubagentActivityRow(role: "", summary: "4 subagents", report: "Working · 1 of 4 reports in · \(exceptions)", selected: false, activate: {})
        let recorder = AnatomyPartRecorder()
        let host = NSHostingView(rootView: row
            .environment(\.themeColors, PreviewFixtures.theme())
            .environment(\.anatomyPartRecorder, recorder))
        let width: CGFloat = 195
        host.frame = CGRect(x: 0, y: 0, width: width, height: 54)
        host.layoutSubtreeIfNeeded()

        let state = try #require(recorder.frames.first { $0.name == "subagentActivity.state" })
        let outcomes = try #require(recorder.frames.first { $0.name == "subagentActivity.exceptions" })
        let font = NSFont.systemFont(ofSize: Typography.Step.small.rawValue)
        #expect(outcomes.frame.width >= (exceptions as NSString).size(withAttributes: [.font: font]).width - 1)
        #expect(outcomes.frame.maxX <= width)
        #expect(state.frame.maxX <= width)
        #expect(outcomes.frame.minY >= state.frame.maxY)
    }

    @Test("Legacy report counts do not masquerade as a state")
    func legacySubagentReportDoesNotInventState() throws {
        let row = SubagentActivityRow(role: "", summary: "Started 4 subagents", report: "1 of 4 reports in", selected: false, activate: {})
        let recorder = AnatomyPartRecorder()
        let host = NSHostingView(rootView: row.environment(\.anatomyPartRecorder, recorder))
        host.frame = CGRect(x: 0, y: 0, width: 330, height: 44)
        host.layoutSubtreeIfNeeded()

        #expect(!recorder.frames.contains { $0.name == "subagentActivity.state" })
        #expect(try row.inspect().find(text: "1 of 4 reports in").string() == "1 of 4 reports in")
    }

    @Test("Conversation uses the native viewport edge and leaves one device pixel for the split",
          arguments: [(CGFloat(1), CGFloat(182.5)), (2, 182)])
    func conversationAtViewportEdge(scale: CGFloat, left: CGFloat) {
        let geometry = ConversationPaneGeometry(cellWidth: 8.25, rowPitch: 20, columns: 51, rows: 26,
                                                verticalSeparators: [.init(col: 22, startRow: 0, endRow: 25)])
        let conversation = GUICellRect(row: 0, col: 23, width: 28, height: 26)

        let pane = geometry.frame(
            for: conversation, viewport: CGSize(width: 427, height: 537), displayScale: scale
        )

        #expect(pane == CGRect(x: left, y: 0, width: 427 - left, height: 537))
    }

    @Test("Parent conversation and child peek stay in their own committed split bounds")
    func conversationBesidePeek() {
        let geometry = ConversationPaneGeometry(cellWidth: 8, rowPitch: 20, columns: 52, rows: 35,
                                                verticalSeparators: [.init(col: 28, startRow: 15, endRow: 34)])
        let viewport = CGSize(width: 420, height: 711)
        let parent = GUICellRect(row: 15, col: 0, width: 28, height: 20)
        let child = GUICellRect(row: 15, col: 29, width: 23, height: 20)

        #expect(geometry.frame(for: parent, viewport: viewport, displayScale: 2) ==
                CGRect(x: 0, y: 300, width: 224, height: 411))
        #expect(geometry.frame(for: child, viewport: viewport, displayScale: 2) ==
                CGRect(x: 224.5, y: 300, width: 195.5, height: 411))

        let upper = GUICellRect(row: 0, col: 0, width: 52, height: 14)
        #expect(geometry.frame(for: upper, viewport: viewport, displayScale: 2) ==
                CGRect(x: 0, y: 0, width: 420, height: 280))
        let only = GUICellRect(row: 0, col: 0, width: 52, height: 35)
        #expect(geometry.frame(for: only, viewport: viewport, displayScale: 2) ==
                CGRect(origin: .zero, size: viewport))
    }

    @Test("Mounted conversation content fills the split above native chrome",
          arguments: [(CGFloat(1200), CGFloat(800), true), (880, 580, true), (560, 480, false)])
    func mountedConversationFillsPane(width: CGFloat, height: CGFloat, split: Bool) throws {
        let gui = GUIState()
        PreviewFixtures.populateAgentChat(gui.agentChatState)
        if split { showFileTreeSidebar(gui) }

        let cellWidth: CGFloat = 8
        let pitch: CGFloat = 20
        let editorWidth = width - (split ? SidebarSizing.defaultWidth : 0)
        let cols = UInt16((editorWidth - cellWidth) / cellWidth)
        let rows = UInt16((height - 70) / pitch)
        let col = split ? cols / 2 + 1 : 0
        // On native GUI, the pane rect starts at row 0 and SplitPaneHeaderView sits in the top 32 pt rail when split.
        gui.agentChatState.setPaneLabel(split ? .focused : .none)
        gui.agentChatState.placeConversation(.init(row: 0, col: col, width: cols - col, height: rows))
        gui.agentChatState.publishConversationPaneGeometry(.init(
            cellWidth: cellWidth, rowPitch: pitch, columns: cols, rows: rows,
            verticalSeparators: split ? [.init(col: col - 1, startRow: 0, endRow: rows - 1)] : []
        ))
        if split {
            gui.agentQueueState.update(.init(
                focused: false, origin: .init(workspaceID: 1, recordID: "conversation"),
                title: "*minga-queue*", summary: "1 queued", removedNote: "", selectedID: nil,
                hints: [], pending: [.init(identity: .init(id: 1, revision: 1), kind: .followUp,
                                            label: "1", preview: "Review the notes", attachmentCount: 0)],
                removed: [], empty: nil
            ))
        }

        let recorder = AnatomyPartRecorder()
        let root = ContentView(
            gui: gui, encoder: { nil }, editorGeometry: { .preview },
            chrome: .preview, onAgentChatVisibleChange: { _ in }
        ) {
            Color.clear.anatomyPart("test.editor")
        }
        .environment(\.anatomyPartRecorder, recorder)
        .environment(\.agentPromptSurface, AgentPromptSurface { _ in AnyView(Color.clear.frame(height: pitch)) })
        .environment(\.themeColors, PreviewFixtures.theme())
        .environment(\.displayScale, 2)
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()

        func part(_ name: String) throws -> CGRect {
            try #require(recorder.frames.first { $0.name == name }).frame
        }
        let viewport = try part("test.editor")
        let pane = try part("conversation.pane")
        let transcript = try part("conversation.transcript")
        let composer = try part("conversation.composer")
        let capsule = try part("conversation.capsule")
        let left = split ? viewport.minX + CGFloat(col - 1) * cellWidth + 0.5 : viewport.minX
        #expect(abs(pane.minX - left) < 1)
        #expect(abs(pane.maxX - viewport.maxX) < 1)
        #expect(abs(pane.minY - viewport.minY - (split ? PaneHeaderMetrics.height : 0)) < 1)
        #expect(abs(pane.maxY - viewport.maxY) < 1)
        #expect(abs(pane.minY - transcript.minY) < 1, "the conversation has no header of its own")
        if split {
            // The split header sits in the shared 32 pt rail above the conversation body.
            let header = try part("conversation.header")
            #expect(abs(header.minY - viewport.minY) < 1)
            #expect(abs(header.height - PaneHeaderMetrics.height) < 1)
            #expect(abs(header.maxY - pane.minY) < 1)
            #expect(abs(header.minX - pane.minX) < 1)
        } else {
            #expect(!recorder.frames.contains { $0.name == "conversation.header" })
        }
        if split {
            let queue = try part("conversation.queue")
            #expect(queue.height > 0)
            #expect(abs(transcript.maxY - queue.minY) < 1)
            #expect(abs(queue.maxY - composer.minY) < 1)
            #expect(abs(queue.minX - pane.minX - Spacing.xl) < 1)
            #expect(abs(pane.maxX - queue.maxX - Spacing.xl) < 1)
        } else {
            #expect(abs(transcript.maxY - composer.minY) < 1)
        }
        #expect(abs(composer.maxY - pane.maxY) < 1)
        #expect(abs(capsule.minX - pane.minX - Spacing.xl) < 1)
        #expect(abs(pane.maxX - capsule.maxX - Spacing.xl) < 1)
    }

    @Test("The editor regains the search toolbar's height when search closes")
    func editorReclaimsSearchToolbarHeight() {
        let gui = agentWorkspaceGUI()
        let windowWidth: CGFloat = 900
        let chatHeight = editorColumnSize(gui, windowWidth: windowWidth).height

        gui.agentChatState.hide()
        let restingHeight = editorColumnSize(gui, windowWidth: windowWidth).height
        gui.searchState.update(active: true, matchCount: 1, currentIndex: 1, flags: 0,
                               query: "editor", sessionID: 1, acknowledgedEditSeq: 0)
        let searchHeight = editorColumnSize(gui, windowWidth: windowWidth).height
        gui.searchState.update(active: false, matchCount: 0, currentIndex: 0, flags: 0,
                               query: "", sessionID: 1, acknowledgedEditSeq: 0)
        let restoredHeight = editorColumnSize(gui, windowWidth: windowWidth).height

        #expect(searchHeight > 0)
        #expect(searchHeight < restingHeight)
        #expect(restoredHeight == restingHeight)
        #expect(chatHeight == restingHeight)
    }

    @Test("With the sidebar open, the shell and its toolbar fit a 420 point window")
    func shellWithSidebarFitsNarrowWindow() {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)

        let shell = minimumWidth(contentView(gui))
        #expect(shell <= narrowWindowWidth, "shell minimum width \(shell)")
    }

    @Test("Every sidebar header and body fits the narrowest presented sidebar",
          arguments: ["file_tree", "observatory", "unknown_kind"])
    func sidebarFitsNarrowestWidth(kind: String) {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)
        let slot: ActiveSidebarSlot = switch kind {
        case "file_tree": .fileTree
        case "observatory": .structuredList(gui.observatoryListState)
        default: {
            let ext = StructuredListState(surface: .extensionSidebar)
            ext.update(Wire.StructuredList(
                surface: .extensionSidebar, instanceID: 1,
                placement: Wire.StructuredListPlacement.sidebar.rawValue,
                offer: 1, focused: true, flags: [], status: .ready,
                selectedID: 0, currentID: 0, title: "Sidebar", hints: [], empty: nil
            ))
            return .structuredList(ext)
        }()
        }
        let header = minimumWidth(NativeSidebarHeader(
            input: gui.shellInput, slot: slot, sendAction: nil,
            projectName: "minga", gitBranch: "main", leadingPadding: SidebarSizing.headerLeadingInset
        ))
        let body = minimumWidth(NativeSidebarBody(input: gui.shellInput, slot: slot, sendAction: nil, frameProbe: nil))

        #expect(header <= SidebarSizing.narrowMinWidth, "header minimum width \(header)")
        #expect(body <= SidebarSizing.narrowMinWidth, "body minimum width \(body)")
    }

    @Test("The narrow file tree header keeps New File in its overflow menu")
    func narrowFileTreeHeaderKeepsNewFile() throws {
        let recorder = LocalActionRecorder<FileTreeHeaderView.Action>()
        let fileTree = FileTreeState()
        PreviewFixtures.populateFileTree(fileTree)
        let header = FileTreeHeaderView(
            fileTreeState: fileTree, sendAction: recorder.handler, branchName: "main",
            leadingPadding: SidebarSizing.headerLeadingInset
        )
            .environment(\.themeColors, ThemeColors())
        let menus = try header.inspect().findAll(ViewType.Menu.self) { menu in
            (try? menu.accessibilityLabel().string()) == "More file tree actions"
        }
        let newFile = try #require(menus.lazy.compactMap { menu in
            try? menu.find(ViewType.Button.self) { button in
                (try? button.labelView().text().string()) == "New File…"
            }
        }.first)

        try newFile.tap()

        #expect(recorder.actions == [.newFile(generation: fileTree.generation, parentID: "")])
    }

    @Test("Long project and branch names truncate so the default-width header keeps its full row")
    func longHeaderNamesTruncateAtDefaultWidth() {
        let fileTree = FileTreeState()
        fileTree.projectRoot = "/tmp/an-exceptionally-long-project-directory-name-for-minga"
        let header = FileTreeHeaderView(
            fileTreeState: fileTree, sendAction: nil, branchName: "feature/an-exceptionally-long-branch-name",
            leadingPadding: SidebarSizing.headerLeadingInset
        )

        // `ViewThatFits` keeps the first row whose ideal width fits, and the full row reports its truncated minimum as its ideal.
        let fullRow = width(header.fixedSize(horizontal: true, vertical: false), offered: 1)

        #expect(fullRow <= SidebarSizing.defaultWidth, "full header row width \(fullRow)")
    }

    @Test("A hidden sidebar leaves the whole width to the editor")
    func hiddenSidebarLeavesEditorAtLeftEdge() throws {
        let gui = agentWorkspaceGUI()
        gui.fileTreeState.visible = false

        let editor = try editorColumnFrame(gui, windowWidth: narrowWindowWidth)

        #expect(editor.minX == 0)
        #expect(editor.width == narrowWindowWidth)
    }

    @Test("With the sidebar open in a 420 point window, the Agent pane keeps a readable width")
    func agentPaneStaysReadableWithSidebar() throws {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)

        let editor = try editorColumnFrame(gui, windowWidth: narrowWindowWidth)

        #expect(editor.width >= SidebarSizing.contentMinWidth, "Agent pane width \(editor.width)")
        // The BEAM said the sidebar is open, so its body still takes space.
        #expect(editor.minX >= SidebarSizing.narrowMinWidth)
        #expect(editor.maxX == narrowWindowWidth)
    }

    @Test("With the sidebar open in a wide window, the sidebar keeps the user's width",
          arguments: [900, 1200] as [CGFloat])
    func wideWindowKeepsSidebarWidth(windowWidth: CGFloat) throws {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)
        let fullSidebar = SidebarSizing.defaultWidth

        let editor = try editorColumnFrame(gui, windowWidth: windowWidth)

        #expect(editor.minX == fullSidebar)
        #expect(editor.width == windowWidth - fullSidebar)
    }

    @Test("The sidebar column is exactly the sidebar's width, with nothing between the tree and the content (#4682)")
    func sidebarColumnHasNoHandleGap() throws {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)
        let container = SidebarContainer(input: gui.shellInput, activeSlot: .fileTree, sendAction: nil, sidebarWidth: .constant(SidebarSizing.defaultWidth))

        #expect(width(container, offered: 2000) == SidebarSizing.defaultWidth)
        // The header's sidebar section uses the same minimum, so the two rows narrow together and stay aligned.
        #expect(minimumWidth(container) == SidebarSizing.narrowMinWidth)
    }

    @Test("The half of the resize handle over the editor takes the pointer from the AppKit editor surface (#4682)")
    func resizeHandleWinsOverEditorSurface() {
        let gui = GUIState()
        showFileTreeSidebar(gui)
        let marker = NSView()
        let root = contentView(gui, editorSurface: PlatformSurface(view: marker)).environment(\.themeColors, PreviewFixtures.theme())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let boundary = SidebarSizing.defaultWidth
        // The view AppKit sends a click at `x` to is the editor surface or a container SwiftUI wraps it in.
        let hitsEditor = { (x: CGFloat) -> Bool in
            guard let hit = host.hitTest(host.convert(NSPoint(x: x, y: 350), to: host.superview)) else { return false }
            return hit === marker || (hit !== host && marker.isDescendant(of: hit))
        }

        // Well inside the editor the AppKit surface takes the click, so the probe sees it...
        #expect(hitsEditor(boundary + 20))
        // ...but within the handle's half over the editor, SwiftUI's handle does.
        #expect(!hitsEditor(boundary + SidebarSizing.resizeHandleWidth / 2 - 1))
        #expect(!hitsEditor(boundary + 1))
    }

    @Test("The sidebar column yields width only below its ideal plus the content minimum")
    func presentedLeadingWidth() {
        let ideal: CGFloat = 280
        let minimum: CGFloat = 140
        let content = SidebarSizing.contentMinWidth
        let width = { (available: CGFloat) in
            SidebarSizing.presentedLeadingWidth(available: available, ideal: ideal, minimum: minimum, contentMinimum: content)
        }

        #expect(width(1200) == ideal)
        #expect(width(ideal + content) == ideal)
        #expect(width(ideal + content - 1) == ideal - 1)
        #expect(width(420) == 420 - content)
        #expect(width(minimum + content) == minimum)
        #expect(width(200) == minimum)
    }

    @Test("A resize drag keeps the saved sidebar width unless it narrows the sidebar on screen",
          arguments: [
              // (start on screen, saved preference, drag, expected saved width)
              (250, 360, 30, 360),   // narrowed, rightward: the layout pins the width, keep the preference
              (200, 300, 130, 330),  // narrowed, rightward past the preference: widen it
              (250, 360, -40, 210),  // narrowed, leftward: narrows below the presented width and lowers the preference
              (240, 240, 40, 280),   // not narrowed, rightward: unchanged behavior
              (240, 240, -40, 200),  // not narrowed, leftward: unchanged behavior
              (240, 240, -100, 180), // not narrowed, leftward past the drag minimum
              (150, 300, 0, 300),    // below the drag minimum, zero drag: 180 does not override the preference
              (150, 300, 20, 300),   // below the drag minimum, rightward: keeps the preference
          ] as [(CGFloat, CGFloat, CGFloat, CGFloat)])
    func draggedWidth(start: CGFloat, preference: CGFloat, translation: CGFloat, expected: CGFloat) {
        #expect(SidebarSizing.draggedWidth(start: start, preference: preference, translation: translation, for: nil) == expected)
    }

    @Test("The composer's controls offer every conversation command, Close included, from one menu",
          arguments: AgentChatControls.HeaderCommand.allCases)
    func composerControlsDispatchCommands(command: AgentChatControls.HeaderCommand) throws {
        let recorder = LocalActionRecorder<AgentChatControls.Action>()
        let state = AgentChatState(status: .idle, model: "claude-sonnet-4")
        let controls = AgentChatControls(state: state, sendAction: recorder.handler)
            .environment(\.themeColors, ThemeColors())
        let menu = try controls.inspect().find(ViewType.Menu.self) { menu in
            (try? menu.accessibilityLabel().string()) == "More Agent actions"
        }
        let button = try menu.find(ViewType.Button.self) { button in
            (try? button.accessibilityLabel().string()) == command.accessibilityLabel
        }

        try button.tap()

        #expect(recorder.actions == [.executeCommand(name: command.rawValue)])
    }

    private func agentWorkspaceGUI() -> GUIState {
        let gui = GUIState()
        PreviewFixtures.populateAgentChat(gui.agentChatState)
        PreviewFixtures.populateAgentWorkspace(gui)
        return gui
    }

    private func contentView(_ gui: GUIState, editorSurface: some View = Color.clear) -> some View {
        ContentView(
            gui: gui,
            encoder: { nil },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            editorSurface
        }
    }

    private func showFileTreeSidebar(_ gui: GUIState) {
        PreviewFixtures.populateFileTree(gui.fileTreeState)
        gui.fileTreeState.visible = true
    }

    private func editorColumnSize(_ gui: GUIState, windowWidth: CGFloat) -> CGSize {
        (try? editorColumnFrame(gui, windowWidth: windowWidth))?.size ?? .zero
    }

    /// Lays out the shell and returns the editor column's frame relative to the shell.
    private func editorColumnFrame(_ gui: GUIState, windowWidth: CGFloat) throws -> CGRect {
        let probe = EditorFrameProbe()
        let surface = Color.clear.onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("shell"))
        } action: { frame in
            probe.frame = frame
        }
        let root = contentView(gui, editorSurface: surface)
            .environment(\.themeColors, PreviewFixtures.theme())
            .coordinateSpace(name: "shell")
        let frame = NSRect(x: 0, y: 0, width: windowWidth, height: 700)
        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = frame
        hostingView.layoutSubtreeIfNeeded()
        return try #require(probe.frame)
    }

    private func minimumWidth<V: View>(_ view: V) -> CGFloat {
        width(view, offered: 1)
    }

    private func width<V: View>(_ view: V, offered: CGFloat) -> CGFloat {
        let themed = view.environment(\.themeColors, PreviewFixtures.theme())
        let host = NSHostingController(rootView: themed)
        let size = host.sizeThatFits(in: CGSize(width: offered, height: 4000))
        return size.width
    }
}

@MainActor
private final class EditorFrameProbe {
    var frame: CGRect?
}

private struct PlatformSurface: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
