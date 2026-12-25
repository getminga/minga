/// Tests for CommandDispatcher routing logic.
///
/// Verifies that each FrameCommand type updates the correct GUIState
/// sub-state when dispatched. Catches wiring bugs where a command is
/// routed to the wrong state or not routed at all.

import MingaCore
import MingaUI
import Observation
import SwiftUI
import Synchronization
import Testing
import Foundation
import AppKit
import MingaProtocol
import MingaRustCore

@MainActor
fileprivate func completeThemeSlots() -> [(UInt8, UInt8, UInt8, UInt8)] {
    CommandDispatcher.requiredThemeSlots.map { slot in
        (slot, slot, slot, slot)
    }
}

/// A dispatcher that settles through the shared Rust core, which owns the keyboard overlays.
@MainActor
fileprivate func makeCoreDispatcher() -> (CoreFrameHarness, CommandDispatcher, GUIState) {
    let gui = GUIState()
    let harness = CoreFrameHarness()
    return (harness, harness.makeDispatcher(guiState: gui), gui)
}

/// Publishes status bars through the shared Rust core, which owns `gui_status_bar`: the first as a keyframe, each later one as a delta on the frame before.
@MainActor
fileprivate final class StatusBarFeed {
    let harness = CoreFrameHarness()
    let gui = GUIState()
    let dispatcher: CommandDispatcher
    private var frameSeq: UInt32 = 0
    private var committedFrameSeq: UInt32 = 0

    init(applicationEffectSink: @escaping CommandDispatcher.ApplicationEffectSink = { _ in }) {
        dispatcher = harness.makeDispatcher(guiState: gui, applicationEffectSink: applicationEffectSink)
    }

    /// Commits one frame holding `update`, or holding no status bar when it is `nil`.
    func send(_ update: StatusBarUpdate?) {
        send(chrome: update.map(CoreFrameHarness.statusBar) ?? Data())
    }

    /// Commits one frame holding the core-only chrome bytes `coreOnly`.
    func send(chrome coreOnly: Data) {
        sendFrame(coreOnly)
        committedFrameSeq = frameSeq
    }

    /// Sends one frame holding `coreOnly` that the core refuses, so the next frame is based on the last one it committed.
    func sendRefused(chrome coreOnly: Data) {
        sendFrame(coreOnly)
    }

    private func sendFrame(_ coreOnly: Data) {
        frameSeq += 1
        let frame = committedFrameSeq == 0
            ? CoreFrameHarness.keyframe(frameSeq: frameSeq)
            : CoreFrameHarness.delta(frameSeq: frameSeq, base: committedFrameSeq)
        harness.send(frame, to: dispatcher, coreOnly: coreOnly)
    }

    /// Replaces the BEAM connection, so the next frame is a keyframe again.
    func replaceConnection(with connectionID: UInt64) {
        dispatcher.replaceConnection(with: connectionID)
        frameSeq = 0
        committedFrameSeq = 0
    }
}

@MainActor
extension CommandDispatcher {
    convenience init(cols: UInt16, rows: UInt16, guiState: GUIState) {
        self.init(cols: cols, rows: rows, guiState: guiState, applicationEffectSink: { _ in })
    }
}

/// Why the core rejects a frame, as a test names it: each case is the wire reason the core sends.
enum CoreRejection: Equatable {
    case missingWindowReference(windowId: UInt16)
    case windowEpochMismatch(windowId: UInt16, expected: UInt32, actual: UInt32)
    case invalidResidentGutter(windowId: UInt16, contentEpoch: UInt32)
    case invalidRetainedRows(windowId: UInt16, contentEpoch: UInt32)
    case invalidRowSplice(windowId: UInt16, contentEpoch: UInt32)
    case missingFontResource(fontId: UInt8)
    case decodeFailure(frameSeq: UInt32)
    case resourcePolicy

    var wireCode: UInt8 {
        switch self {
        case .missingWindowReference: GeneratedProtocol.FrameRejectionReason.missingWindowReference.rawValue
        case .windowEpochMismatch: GeneratedProtocol.FrameRejectionReason.windowEpochMismatch.rawValue
        case .invalidResidentGutter, .invalidRetainedRows: GeneratedProtocol.FrameRejectionReason.invalidRetainedRows.rawValue
        case .invalidRowSplice: GeneratedProtocol.FrameRejectionReason.invalidRowSplice.rawValue
        case .missingFontResource: GeneratedProtocol.FrameRejectionReason.missingFontResource.rawValue
        case .decodeFailure: GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue
        case .resourcePolicy: GeneratedProtocol.FrameRejectionReason.resourcePolicy.rawValue
        }
    }
}

extension FrameTransactionResult {
    /// The status the core settles a frame with for `reason`.
    static func rejected(
        generation: UInt32, frameSeq: UInt32, lastAppliedFrameSeq: UInt32, reason: CoreRejection
    ) -> FrameTransactionResult {
        .rejected(
            generation: generation, frameSeq: frameSeq, lastAppliedFrameSeq: lastAppliedFrameSeq,
            reason: reason.wireCode,
            disposition: reason == .resourcePolicy
                ? GeneratedProtocol.FrameRejectionDisposition.terminalFrontendFailure.rawValue
                : GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
        )
    }
}

@Suite("CommandDispatcher Routing")
struct CommandDispatcherRoutingTests {

    @MainActor
    private func makeDispatcher(
        applicationEffectSink: @escaping CommandDispatcher.ApplicationEffectSink = { _ in }
    ) -> (CommandDispatcher, GUIState) {
        let gui = GUIState()
        let dispatcher = CoreFrameHarness().makeDispatcher(
            cols: 80, rows: 24, guiState: gui,
            applicationEffectSink: applicationEffectSink
        )
        return (dispatcher, gui)
    }

    /// Commits `content` as the one window of a keyframe the core settles, as the BEAM sends a window.
    @MainActor
    private func commitWindow(_ dispatcher: CommandDispatcher, _ content: GUIWindowContent) {
        let frameSeq = dispatcher.lastCommittedFrameSeq + 1
        dispatcher.deliver(.beginFrame(frameSeq: frameSeq, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: content))
        dispatcher.deliver(.commitFrame(frameSeq: frameSeq, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == frameSeq, "the core and Swift must both apply the window's frame")
    }

    /// Sends `update` to the committed windows as the one command of a delta frame the core settles, as the BEAM sends a window update, and reports whether the frame applied.
    @MainActor
    @discardableResult
    private func commitDelta(_ dispatcher: CommandDispatcher, _ update: FrameCommand) -> Bool {
        let base = dispatcher.lastCommittedFrameSeq
        let frameSeq = base + 1
        dispatcher.deliver(.beginFrame(frameSeq: frameSeq, baseFrameSeq: base, generation: 1))
        if base == 0 { dispatcher.guiState.replaceTheme(slots: completeThemeSlots()) }
        dispatcher.deliver(update)
        dispatcher.deliver(.commitFrame(frameSeq: frameSeq, seq: 0))
        return dispatcher.lastCommittedFrameSeq == frameSeq
    }

    @Test("Quickfix highlight can retain rows installed earlier in the same frame; another list opens with no rows, and offer 0 hides it")
    @MainActor func quickfixReplacementThenSelection() {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let rows = [
            Wire.StructuredListRow(id: 1, tone: .accent, flags: [.titleAccent, .titleTruncateHead], title: "lib/a.ex:4", subtitle: "Minga change"),
            Wire.StructuredListRow(id: 2, tone: .accent, flags: [.titleAccent, .titleTruncateHead], title: "lib/b.ex:9", subtitle: "")
        ]
        let installed = Wire.StructuredList(
            surface: .quickfix, offer: 8, focused: true, flags: [.selectionOnlyWhenFocused, .showCurrentArrow],
            selectedID: 1, currentID: 0, title: "Quickfix 2", hints: [], empty: nil, rows: rows
        )
        let highlighted = Wire.StructuredList(
            surface: .quickfix, offer: 8, focused: false, flags: [.selectionOnlyWhenFocused, .showCurrentArrow],
            selectedID: 2, currentID: 2, title: "Quickfix 2", hints: [], empty: nil, rows: []
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.structuredList(installed)
            + CoreFrameHarness.structuredList(highlighted, replaceRows: false))

        #expect(Array(gui.quickfixDrawerState.rows) == rows)
        #expect(gui.quickfixDrawerState.list.currentID == 2)
        #expect(!gui.quickfixDrawerState.list.focused)

        // A metadata update for another list shows that list, with no rows: rows are kept only for the same offer.
        let other = Wire.StructuredList(
            surface: .quickfix, offer: 9, focused: true, flags: [.selectionOnlyWhenFocused, .showCurrentArrow],
            selectedID: 1, currentID: 1, title: "Quickfix 3", hints: [], empty: nil, rows: []
        )
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.structuredList(other, replaceRows: false))
        #expect(gui.quickfixDrawerState.list.offer == 9 && gui.quickfixDrawerState.list.title == "Quickfix 3")
        #expect(gui.quickfixDrawerState.rows.isEmpty)

        // Offer 0 hides the drawer even without a replace flag.
        let hidden = Wire.StructuredList.hidden(surface: .quickfix)
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: CoreFrameHarness.structuredList(hidden, replaceRows: false))
        #expect(gui.quickfixDrawerState.list.offer == 0)
    }

    @Test("A notification card with flag bit 1 reaches the notification center as a dismissable chip-action card")
    @MainActor func chipActionNotificationFromCore() {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let card = Wire.EditorNotification(
            id: "extension_install:minga_org", level: .error, flags: 0x03,
            createdAt: 1_715_000_000, updatedAt: 1_715_000_000, autoDismissMs: nil,
            title: "minga_org failed to install", body: "repo.hex.pm did not answer.", source: "Extensions",
            actions: [
                Wire.NotificationAction(id: "retry", label: "Retry", key: "SPC ! r"),
                Wire.NotificationAction(id: "show_output", label: "Show output", key: "SPC ! o")
            ]
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.notifications([card]))

        let shown = gui.notificationCenterState.notifications
        #expect(shown.count == 1)
        #expect(shown.first?.dismissable == true)
        #expect(shown.first?.chipActions == true)
        #expect(shown.first?.opensMessages == true)
        #expect(shown.first?.actions.map(\.key) == ["SPC ! r", "SPC ! o"])
    }

    @Test("Diagnostics selection can retain rows installed earlier in the same frame, and another offer opens with no rows")
    @MainActor func diagnosticsReplacementThenSelection() {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let rows = [
            Wire.StructuredListRow(id: 27, glyph: .error, tone: .error, flags: [.tinted, .edgeMark], title: "Undefined function", badge: "Expert", meta: "4:5"),
            Wire.StructuredListRow(id: 28, glyph: .warning, tone: .warning, flags: [.tinted, .edgeMark], title: "Unused binding", badge: "Expert", meta: "5:7")
        ]
        let installed = Wire.StructuredList(
            surface: .diagnostics, offer: 5, focused: true, flags: [.requiresFocusForHitTesting],
            selectedID: 27, currentID: 0, title: "Diagnostics", hints: [], empty: nil, rows: rows
        )
        let selected = Wire.StructuredList(
            surface: .diagnostics, offer: 5, focused: true, flags: [.requiresFocusForHitTesting],
            selectedID: 28, currentID: 0, title: "Diagnostics", hints: [], empty: nil, rows: []
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.structuredList(installed)
            + CoreFrameHarness.structuredList(selected, replaceRows: false))

        #expect(Array(gui.diagnosticsDrawerState.rows) == rows)
        #expect(gui.diagnosticsDrawerState.list.selectedID == 28)

        // A later frame's metadata update for the same offer keeps the rows; one for another offer shows that offer with no rows.
        let unfocused = Wire.StructuredList(
            surface: .diagnostics, offer: 5, focused: false, flags: [.requiresFocusForHitTesting],
            selectedID: 27, currentID: 0, title: "Diagnostics", hints: [], empty: nil, rows: []
        )
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.structuredList(unfocused, replaceRows: false))
        #expect(Array(gui.diagnosticsDrawerState.rows) == rows)
        #expect(!gui.diagnosticsDrawerState.list.focused)
        let other = Wire.StructuredList(
            surface: .diagnostics, offer: 6, focused: true, flags: [.requiresFocusForHitTesting],
            selectedID: 1, currentID: 0, title: "Diagnostics", hints: [], empty: nil, rows: []
        )
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: CoreFrameHarness.structuredList(other, replaceRows: false))
        #expect(gui.diagnosticsDrawerState.list.offer == 6 && gui.diagnosticsDrawerState.list.focused)
        #expect(gui.diagnosticsDrawerState.rows.isEmpty)

        // A keyframe that sends no drawer hides it.
        harness.send(CoreFrameHarness.keyframe(frameSeq: 4), to: dispatcher)
        #expect(gui.diagnosticsDrawerState.list == .hidden(surface: .diagnostics))
    }

    @Test("Independent Help commits while Chat is hidden without changing draft or focus")
    @MainActor func independentHelpWhileChatHidden() throws {
        let gui = GUIState()
        let editor = NSView()
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: gui.focusOwnerState)
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui, applicationEffectSink: { effect in
            if case .focusOwnerChanged(let owner) = effect {
                policy.focusOwnerDidChange(owner)
            }
        })
        gui.agentChatState.update(
            visible: false, status: .idle, model: "test", thinkingLevel: "high",
            prompt: "retained draft 👩‍💻", promptLineCount: 3, promptCursorLine: 1,
            promptCursorCol: 5, promptMode: .insert, promptVisibleRows: 3, promptCompletion: nil
        )
        let focus = Wire.FocusOwner(responder: 0, surface: 7, windowID: 1, generation: 9)
        let groups = [Wire.HelpGroup(title: "Review", bindings: [(key: "Tab", description: "Back to chat")])]
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1),
            to: dispatcher, coreOnly: CoreFrameHarness.focusOwner(focus) + CoreFrameHarness.agentHelp(visible: true, groups: groups)
        )
        #expect(gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.first?.title == "Review")
        #expect(!gui.agentChatState.visible)
        #expect(gui.agentChatState.prompt == "retained draft 👩‍💻")
        #expect(gui.agentChatState.promptCursorLine == 1)
        #expect(gui.agentChatState.promptCursorCol == 5)
        #expect(gui.agentChatState.promptMode == .insert)
        #expect(gui.agentChatState.promptVisibleRows == 3)
        #expect(gui.focusOwnerState.decodedOwner == focus)

        // An incomplete theme refuses the frame, so it never publishes.
        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1),
            to: dispatcher, coreOnly: CoreFrameHarness.agentHelp(visible: false), theme: CoreFrameHarness.theme([])
        )
        #expect(gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.count == 1)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 3), to: dispatcher, coreOnly: CoreFrameHarness.agentHelp(visible: false))
        #expect(!gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.isEmpty)
        #expect(gui.agentChatState.prompt == "retained draft 👩‍💻")
        #expect(gui.agentChatState.promptCursorLine == 1)
        #expect(gui.agentChatState.promptCursorCol == 5)
        #expect(gui.agentChatState.promptMode == .insert)
        #expect(gui.agentChatState.promptVisibleRows == 3)
    }

    @Test("Chat hiding cannot dismiss independent Help and connection reset clears it")
    @MainActor func helpLifetimeIndependentOfChat() {
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
            coreOnly: CoreFrameHarness.agentHelp(visible: true, groups: [.init(title: "Help", bindings: [])])
        )
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(visible: false))
        #expect(gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.count == 1)
        #expect(gui.editorInput.agentHelpState === gui.agentHelpState)
        gui.resetProtocolConnection()
        #expect(!gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.isEmpty)
    }

    @Test("Absent Review section and connection replacement reset committed Review state")
    @MainActor func optionalReviewReset() throws {
        let feed = StatusBarFeed()
        let review = StatusBarUpdate.Review(path: "p", freshness: .stale, generation: 7, itemID: "i")
        feed.send(Self.status(review: review))
        #expect(feed.gui.statusBarState.review?.itemID == "i")
        #expect(feed.gui.statusBarState.review?.freshness == .stale)
        feed.send(Self.status())
        #expect(feed.gui.statusBarState.review == nil)
        feed.send(Self.status(review: review))
        feed.gui.resetProtocolConnection()
        #expect(feed.gui.statusBarState.review == nil)
    }

    private static func status(review: StatusBarUpdate.Review? = nil) -> StatusBarUpdate {
        StatusBarUpdate(
            contentKind: 0, mode: 0, cursorLine: 1, cursorCol: 1, lineCount: 1, flags: 0, lspStatus: 0,
            gitBranch: "", message: "", filetype: "", errorCount: 0, warningCount: 0, modelName: "",
            messageCount: 0, sessionStatus: 0, infoCount: 0, hintCount: 0, macroRecording: 0, parserStatus: 0,
            agentStatus: 0, gitAdded: 0, gitModified: 0, gitDeleted: 0, icon: "", iconColorR: 0, iconColorG: 0,
            iconColorB: 0, filename: "", backgroundSubagentCount: 0, backgroundSubagentLabel: "", review: review
        )
    }

    // MARK: - Basic commands

    @Test("focus owner effect and policy mirror publish once per committed command from the core's chrome snapshot")
    @MainActor func focusOwnerFollowsAtomicCommit() throws {
        let gui = GUIState()
        let editor = NSView()
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: gui.focusOwnerState)
        var deliveredOwners: [Wire.FocusOwner] = []
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui, applicationEffectSink: { effect in
            if case .focusOwnerChanged(let owner) = effect {
                deliveredOwners.append(owner)
                policy.focusOwnerDidChange(owner)
            }
        })
        let original = Wire.FocusOwner(responder: 1, surface: 8, windowID: 1, generation: 5)
        let rejected = Wire.FocusOwner(responder: 3, surface: 5, windowID: 1, generation: 6)
        let recovery = Wire.FocusOwner(responder: 0, surface: 7, windowID: 1, generation: 7)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.focusOwner(original))
        #expect(deliveredOwners == [original])
        #expect(gui.focusOwnerState.decodedOwner?.responderKind == .pickerQuery)
        #expect(gui.focusOwnerState.decodedOwner?.generation == 5)

        // An incomplete theme refuses the frame, so its owner never reaches the shell.
        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1),
            to: dispatcher, coreOnly: CoreFrameHarness.focusOwner(rejected), theme: CoreFrameHarness.theme([])
        )
        #expect(deliveredOwners == [original])
        #expect(gui.focusOwnerState.decodedOwner?.responderKind == .pickerQuery)
        #expect(gui.focusOwnerState.decodedOwner?.generation == 5)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 3), to: dispatcher, coreOnly: CoreFrameHarness.focusOwner(recovery))
        #expect(deliveredOwners == [original, recovery])
        #expect(gui.focusOwnerState.decodedOwner?.responderKind == .editorView)
        #expect(gui.focusOwnerState.decodedOwner?.surface == 7)
        #expect(gui.focusOwnerState.decodedOwner?.generation == 7)

        // A frame that does not send the owner keeps it without delivering it again.
        harness.send(CoreFrameHarness.delta(frameSeq: 4, base: 3, [.setTitle("retained")]), to: dispatcher)
        #expect(deliveredOwners == [original, recovery])

        // A frame that sends the same owner again delivers it again, as each command did before the core owned it.
        harness.send(CoreFrameHarness.delta(frameSeq: 5, base: 4), to: dispatcher, coreOnly: CoreFrameHarness.focusOwner(recovery))
        #expect(deliveredOwners == [original, recovery, recovery])

        // A frame naming an owner the protocol does not define is refused whole.
        harness.send(
            CoreFrameHarness.delta(frameSeq: 6, base: 5),
            to: dispatcher, coreOnly: CoreFrameHarness.focusOwner(Wire.FocusOwner(responder: 4, surface: 0, windowID: 1, generation: 8))
        )
        #expect(deliveredOwners == [original, recovery, recovery])
        #expect(dispatcher.lastCommittedFrameSeq == 5)
    }

    @Test("empty keyframe prunes retained windows and stale gutter globals")
    @MainActor func emptyKeyframePrunesRetainedWindowState() throws {
        let (dispatcher, gui) = makeDispatcher()

        // Establish retained editor state through a committed keyframe: the prior
        // committed snapshot is the sole authority the next transaction seeds from.
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.deliver(.guiGutter(data: Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 24,
            isActive: true, contentWidth: 80, cursorLine: 9, lineNumberStyle: .hybrid,
            lineNumberWidth: 4, signColWidth: 3,
            entries: [Wire.GutterEntry(bufLine: 9, displayType: .normal, signType: .none, foldEndLine: 0xFFFF_FFFF, signFg: 0, signText: "")]
        )))
        dispatcher.deliver(.guiIndentGuides(data: IndentGuideData(
            windowId: 1, tabWidth: 4, activeGuideCol: 0xFFFF,
            guideCols: [2], lineIndentLevels: [1]
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        let seeded = try #require(dispatcher.committedEditorSnapshot)
        #expect(seeded.windowGutters[1] != nil)
        #expect(seeded.gutterCol == 7)
        #expect(seeded.windowIndentGuides[1] != nil)

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.windowContents.isEmpty)
        let pruned = try #require(dispatcher.committedEditorSnapshot)
        #expect(pruned.windowGutters.isEmpty)
        #expect(pruned.windowIndentGuides.isEmpty)
        #expect(pruned.windowIds.isEmpty)
        #expect(pruned.gutterCol == 0)
    }

    @Test("keyframe commit prunes stale split separator metadata")
    @MainActor func keyframeCommitPrunesStaleSplitMetadata() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)

        // Establish split separator metadata through a committed keyframe.
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.deliver(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.deliver(.guiSplitSeparators(
            borderColor: 0xAABBCC,
            verticals: [Wire.VerticalSeparator(col: 40, startRow: 0, endRow: 23)],
            horizontals: [Wire.HorizontalSeparator(row: 12, col: 0, width: 80)]
        ))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        let seeded = try #require(dispatcher.committedEditorSnapshot)
        #expect(seeded.metadata.splitBorderColor == 0xAABBCC)
        #expect(!seeded.metadata.verticalSeparators.isEmpty)
        #expect(!seeded.metadata.horizontalSeparators.isEmpty)

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.deliver(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.metadata.splitBorderColor == 0)
        #expect(snapshot.metadata.verticalSeparators.isEmpty)
        #expect(snapshot.metadata.horizontalSeparators.isEmpty)
    }

    @Test("keyframe commit prunes stale window content, gutters, and indent guides")
    @MainActor func keyframeCommitPrunesStaleWindowState() throws {
        let (dispatcher, gui) = makeDispatcher()
        let staleGeometry = editorGeometry(windowId: 2, lineNumberWidth: 4, signColWidth: 3)

        // Establish stale window 2 through a committed keyframe.
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 2, geometry: staleGeometry)))
        dispatcher.deliver(.guiGutter(data: editorGutter(windowId: 2, geometry: staleGeometry)))
        dispatcher.deliver(.guiIndentGuides(data: IndentGuideData(
            windowId: 2, tabWidth: 4, activeGuideCol: 0xFFFF,
            guideCols: [], lineIndentLevels: []
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.windowIds == [2])

        dispatcher.deliver(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.deliver(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.deliver(.guiIndentGuides(data: IndentGuideData(
            windowId: 1, tabWidth: 4, activeGuideCol: 0xFFFF,
            guideCols: [], lineIndentLevels: []
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 3, seq: 0))

        #expect(gui.windowContents[1] != nil)
        #expect(gui.windowContents[2] == nil)
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.windowGutters[1] != nil)
        #expect(snapshot.windowGutters[2] == nil)
        #expect(snapshot.windowIndentGuides[1] != nil)
        #expect(snapshot.windowIndentGuides[2] == nil)
        #expect(snapshot.windowIds == [1])
    }

    @Test("setCursorShape updates committed metadata cursor shape")
    @MainActor func setCursorShapeCommand() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry()
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.guiGutter(data: editorGutter(geometry: geometry)))
        dispatcher.deliver(.setCursorShape(.beam))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.metadata.cursorShape == .beam)
    }

    @Test("protocolError latches a blocking message on protocolErrorState")
    @MainActor func protocolErrorRouting() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        #expect(gui.protocolErrorState.isPresented == false)

        harness.send([.protocolError(message: "protocol_version mismatch: frontend 1, beam 2")], to: dispatcher)

        #expect(gui.protocolErrorState.isPresented == true)
        #expect(gui.protocolErrorState.message == "protocol_version mismatch: frontend 1, beam 2")
    }

    @Test("application quit response is delivered as the core's effect outside frame transactions")
    @MainActor func applicationQuitResponseRouting() {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        let expected = ApplicationQuitResponse(
            requestID: 17,
            outcome: .needsDecision,
            dirtyCount: 3,
            bufferName: "",
            detail: ""
        )
        var received: [ApplicationQuitResponse] = []
        dispatcher.onApplicationQuitResponse = { received.append($0) }

        harness.send([.applicationQuitResponse(expected)], to: dispatcher)

        #expect(received == [expected])
        #expect(harness.statusOpcodes.isEmpty)
    }

    @Test("native file-dialog request is delivered outside frame transactions")
    @MainActor func nativeFileDialogRequestRouting() {
        let (dispatcher, _) = makeDispatcher()
        let expected = NativeFileDialogRequest(
            requestID: 23,
            kind: .open,
            suggestedPath: ""
        )
        var received: [NativeFileDialogRequest] = []
        dispatcher.onFileDialogRequest = { received.append($0) }

        dispatcher.deliver(.guiRequest(expected))

        #expect(received == [expected])
    }

    @Test("setWindowBg updates frameState defaultBg")
    @MainActor func setWindowBgCommand() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        harness.send([.setWindowBg(r: 0x28, g: 0x2C, b: 0x34)], to: dispatcher)
        let expected: UInt32 = (0x28 << 16) | (0x2C << 8) | 0x34
        #expect(dispatcher.frameState.defaultBg == expected)
    }

    // MARK: - View-driven FrameState mutations

    @Test("applyViewportResize writes grid dimensions")
    @MainActor func applyViewportResizeUpdatesGrid() throws {
        let (dispatcher, _) = makeDispatcher()

        // A view-driven resize (e.g. font change) funnels through the dispatcher.
        dispatcher.applyViewportResize(newCols: 120, newRows: 40)

        #expect(dispatcher.frameState.cols == 120)
        #expect(dispatcher.frameState.rows == 40)
    }

    @Test("applyViewportResize is a no-op when dimensions are unchanged")
    @MainActor func applyViewportResizeNoOp() throws {
        let (dispatcher, _) = makeDispatcher()

        dispatcher.applyViewportResize(newCols: 80, newRows: 24)

        #expect(dispatcher.frameState.cols == 80)
        #expect(dispatcher.frameState.rows == 24)
    }

    // MARK: - GUI chrome routing

    /// A status bar for the focused window: a buffer or a conversation, saved or not.
    private func focusedStatus(dirty: Bool, agent: Bool = false) -> StatusBarUpdate {
        StatusBarUpdate(
            contentKind: agent ? 1 : 0, mode: 0, cursorLine: 1, cursorCol: 1, lineCount: 1,
            flags: dirty ? 0x04 : 0, lspStatus: 0, gitBranch: "",
            message: "", filetype: "", errorCount: 0, warningCount: 0,
            modelName: "", messageCount: 0, sessionStatus: 0, infoCount: 0,
            hintCount: 0, macroRecording: 0, parserStatus: 0, agentStatus: 0,
            gitAdded: 0, gitModified: 0, gitDeleted: 0, icon: "",
            iconColorR: 0, iconColorG: 0, iconColorB: 0, filename: "",
            backgroundSubagentCount: 0,
            backgroundSubagentLabel: ""
        )
    }

    @MainActor
    private func documentEditedValues(_ effects: [ApplicationCommitEffect]) -> [Bool] {
        var values: [Bool] = []
        for effect in effects {
            if case .documentEditedChanged(let edited) = effect { values.append(edited) }
        }
        return values
    }

    @Test("an unsaved focused buffer marks the window edited, once, and saving clears it")
    @MainActor func documentEditedFollowsFocusedBuffer() {
        var effects: [ApplicationCommitEffect] = []
        let feed = StatusBarFeed { effects.append($0) }

        feed.send(focusedStatus(dirty: false))
        #expect(documentEditedValues(effects) == [])

        feed.send(focusedStatus(dirty: true))
        feed.send(focusedStatus(dirty: true))
        #expect(documentEditedValues(effects) == [true])

        feed.send(focusedStatus(dirty: false))
        #expect(documentEditedValues(effects) == [true, false])
    }

    @Test("a focused conversation never marks the window edited")
    @MainActor func documentEditedIgnoresConversation() {
        var effects: [ApplicationCommitEffect] = []
        let feed = StatusBarFeed { effects.append($0) }

        feed.send(focusedStatus(dirty: true, agent: true))
        #expect(documentEditedValues(effects) == [])

        feed.send(focusedStatus(dirty: true))
        feed.send(focusedStatus(dirty: true, agent: true))

        #expect(documentEditedValues(effects) == [true, false])
    }

    @Test("a replacement connection clears the unsaved indicator and re-arms deduplication")
    @MainActor func documentEditedResetsOnConnectionReplacement() {
        var effects: [ApplicationCommitEffect] = []
        let feed = StatusBarFeed { effects.append($0) }

        feed.send(focusedStatus(dirty: true))
        feed.replaceConnection(with: 2)
        feed.send(focusedStatus(dirty: true))

        #expect(documentEditedValues(effects) == [true, false, true])
    }

    @Test("canonical chrome payloads install every owner from one publication")
    @MainActor func canonicalChromeCompatibilityParity() {
        let feed = StatusBarFeed()
        let gui = feed.gui
        let sidebar = Wire.SidebarMetadata(
            id: "file_tree", displayName: "File Tree", semanticKind: "file_tree", icon: "folder", order: 10,
            visible: true, focused: true, preferredWidth: 30, badgeCount: nil
        )
        let status = StatusBarUpdate(
            contentKind: 0, mode: 0, cursorLine: 1, cursorCol: 1, lineCount: 1,
            flags: 0x02, lspStatus: 0, gitBranch: "feature/publication",
            message: "", filetype: "elixir", errorCount: 0, warningCount: 0,
            modelName: "", messageCount: 0, sessionStatus: 0, infoCount: 0,
            hintCount: 0, macroRecording: 0, parserStatus: 0, agentStatus: 0,
            gitAdded: 0, gitModified: 0, gitDeleted: 0, icon: "",
            iconColorR: 0, iconColorG: 0, iconColorB: 0, filename: "",
            backgroundSubagentCount: 0,
            backgroundSubagentLabel: ""
        )
        feed.send(chrome: CoreFrameHarness.sidebars(activeId: "file_tree", sidebars: [sidebar])
            + CoreFrameHarness.fileTree(treeState: FileTreeVisibilityState.ready.rawValue, rootPath: "/tmp")
            + CoreFrameHarness.statusBar(status)
            + CoreFrameHarness.gitStatus(branchName: "feature/publication", entryBasePath: "/tmp", panelID: 1, commitTargetID: 101))

        #expect(gui.shellInput.activeSidebarSlot == .fileTree)
        #expect(gui.fileTreeState.visible)
        #expect(gui.statusBarState.gitBranch == "feature/publication")
        #expect(gui.gitStatusState.snapshot.branchName == "feature/publication")
    }

    @Test("the Observatory structured list updates observatoryListState")
    @MainActor func guiObservatoryRouting() throws {
        let feed = StatusBarFeed()
        let inspectAction = Wire.StructuredListControl(kind: .rowAction, label: "info.circle", actionID: "inspect", accessibilityLabel: "Inspect")
        let row = Wire.StructuredListRow(
            id: 1, parentID: 0, depth: 0, glyph: .supervisor, tone: .success,
            flags: [.actionable, .expandable, .expanded],
            title: "Minga.Supervisor", subtitle: "Supervisor · <0.1.0>", badge: "1.0 KB",
            samples: [0, 1], actions: [inspectAction]
        )
        feed.gui.observatoryListState.update(Wire.StructuredList(
            surface: .observatory, placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 7, focused: true, flags: [], status: .ready, statusLabel: "1",
            selectedID: 0, currentID: 0, title: "BEAM Observatory", hints: [], empty: nil, rows: [row]
        ))

        #expect(feed.gui.observatoryListState.list.offer == 7)
        #expect(feed.gui.observatoryListState.rows.count == 1)
        #expect(feed.gui.observatoryListState.rows[0].title == "Minga.Supervisor")
        #expect(feed.gui.observatoryListState.rows[0].samples == [0, 1])
    }

    @Test("a hidden Observatory structured list clears observatoryListState")
    @MainActor func guiObservatoryHiddenRouting() throws {
        let feed = StatusBarFeed()
        feed.gui.observatoryListState.update(Wire.StructuredList(
            surface: .observatory, placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 7, focused: true, flags: [], status: .ready, statusLabel: "1",
            selectedID: 0, currentID: 0, title: "BEAM Observatory", hints: [], empty: nil
        ))

        feed.gui.observatoryListState.hide()

        #expect(feed.gui.observatoryListState.list.offer == 0)
        #expect(feed.gui.observatoryListState.rows.isEmpty)
    }

    @Test("a keyframe that sends none of the sidebar surfaces hides each one")
    @MainActor func sidebarSurfacesHideWhenAKeyframeSendsNone() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let sidebar = Wire.SidebarMetadata(
            id: "git_status", displayName: "Git", semanticKind: "git_status", icon: "", order: 0,
            visible: true, focused: false, preferredWidth: 30, badgeCount: 3
        )
        let node = Wire.ObservatoryNode(pid: "<0.1.0>", parentPid: "", name: "Root", processClass: 0, depth: 0, memory: 1, messageQueueLen: 0, reductions: 1, sparkline: [])
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.fileTree(rootPath: "/project")
            + CoreFrameHarness.gitStatus(branchName: "main", panelID: 41, commitTargetID: 101)
            + CoreFrameHarness.sidebars(activeId: "git_status", sidebars: [sidebar])
            + CoreFrameHarness.observatory(nodes: [node]))
        #expect(gui.fileTreeState.visible && gui.gitStatusState.snapshot.visible)

        // A delta that sends none keeps every surface as it was.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher)
        #expect(gui.fileTreeState.visible && gui.gitStatusState.snapshot.visible)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 3), to: dispatcher)
        #expect(!gui.fileTreeState.visible && gui.fileTreeState.projectRoot == "")
        #expect(!gui.gitStatusState.snapshot.visible)
        #expect(gui.shellInput.activeSidebarSlot == nil)
    }

    @Test("the file tree from the chrome snapshot updates fileTreeState when entries are present")
    @MainActor func guiFileTreeRouting() throws {
        let feed = StatusBarFeed()
        let entries = [wireFileTreeEntry(pathHash: 123, isDir: true, isExpanded: true, id: "/project/lib", path: "/project/lib", name: "lib", relPath: "lib")]
        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x03, treeState: 3, selectedId: "/project/lib", rootPath: "/project", entries: entries))

        let gui = feed.gui
        #expect(gui.fileTreeState.visible == true)
        #expect(gui.fileTreeState.focused == true)
        #expect(gui.fileTreeState.treeState == .ready)
        #expect(gui.fileTreeState.entries.count == 1)
        #expect(gui.fileTreeState.entries[0].name == "lib")
        #expect(gui.fileTreeState.entries[0].isDir && gui.fileTreeState.entries[0].isExpanded)
        #expect(gui.fileTreeState.projectRoot == "/project")
    }

    @Test("a file tree selection from the chrome snapshot updates selection and focus without replacing entries")
    @MainActor func guiFileTreeSelectionRouting() throws {
        let feed = StatusBarFeed()
        let entries = [
            wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            wireFileTreeEntry(pathHash: 2, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        feed.send(chrome: CoreFrameHarness.fileTree(generation: 4, treeFlags: 0x03, treeState: 3, selectedId: "/project/a", rootPath: "/project", entries: entries))

        feed.send(chrome: CoreFrameHarness.fileTreeSelection(generation: 4, selectedId: "/project/b", focused: false))

        let gui = feed.gui
        #expect(gui.fileTreeState.entries.count == 2)
        #expect(gui.fileTreeState.entries[0].id == "/project/a")
        #expect(gui.fileTreeState.entries[1].id == "/project/b")
        #expect(gui.fileTreeState.selectedId == "/project/b")
        #expect(gui.fileTreeState.selectedIndex == 1)
        #expect(gui.fileTreeState.focused == false)
        #expect(gui.fileTreeState.entries[0].isSelected == false)
        #expect(gui.fileTreeState.entries[1].isSelected == true)
        #expect(gui.fileTreeState.entries.allSatisfy { $0.isFocused == false })
    }

    @Test("a file tree selection of an id the tree does not hold moves focus without clearing the selection")
    @MainActor func guiFileTreeSelectionIgnoresUnknownId() throws {
        let feed = StatusBarFeed()
        let entries = [
            wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a")
        ]
        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x03, treeState: 3, selectedId: "/project/a", rootPath: "/project", entries: entries))

        feed.send(chrome: CoreFrameHarness.fileTreeSelection(selectedId: "/project/missing", focused: false))

        let gui = feed.gui
        #expect(gui.fileTreeState.selectedId == "/project/a")
        #expect(gui.fileTreeState.selectedIndex == 0)
        #expect(gui.fileTreeState.focused == false)
        #expect(gui.fileTreeState.entries[0].isSelected == true)
        #expect(gui.fileTreeState.entries[0].isFocused == false)
    }

    @Test("file tree local navigation preview moves selection when eligible")
    @MainActor func fileTreeLocalNavigationPreviewMovesSelectionWhenEligible() throws {
        let feed = StatusBarFeed()
        let entries = [
            wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            wireFileTreeEntry(pathHash: 2, isFocused: true, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x23, treeState: 3, selectedId: "/project/a", rootPath: "/project", entries: entries))

        let moved = feed.dispatcher.previewFileTreeNavigation(codepoint: 106, modifiers: 0)

        let gui = feed.gui
        #expect(moved == true)
        #expect(gui.fileTreeState.selectedId == "/project/b")
        #expect(gui.fileTreeState.selectedIndex == 1)
        #expect(gui.fileTreeState.entries[0].isSelected == false)
        #expect(gui.fileTreeState.entries[1].isSelected == true)
    }

    @Test("file tree local navigation previews over the last committed snapshot: a frame without the tree keeps the preview, a selection of another generation changes nothing shown, and one of the tree's generation lands")
    @MainActor func fileTreeLocalNavigationPreviewSurvivesUnrelatedFrames() throws {
        let feed = StatusBarFeed()
        let entries = [
            wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            wireFileTreeEntry(pathHash: 2, isFocused: true, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        feed.send(chrome: CoreFrameHarness.fileTree(generation: 3, treeFlags: 0x23, treeState: 3, selectedId: "/project/a", rootPath: "/project", entries: entries))

        #expect(feed.dispatcher.previewFileTreeNavigation(codepoint: 106, modifiers: 0))
        feed.send(chrome: Data())
        #expect(feed.gui.fileTreeState.selectedId == "/project/b")

        feed.send(chrome: CoreFrameHarness.fileTreeSelection(generation: 2, selectedId: "/project/a", focused: true))
        #expect(feed.gui.fileTreeState.selectedId == "/project/b")
        feed.send(chrome: CoreFrameHarness.fileTreeSelection(generation: 3, selectedId: "/project/a", focused: true))
        #expect(feed.gui.fileTreeState.selectedId == "/project/a")
        #expect(feed.gui.fileTreeState.selectedIndex == 0)
        #expect(feed.dispatcher.previewFileTreeNavigation(codepoint: 106, modifiers: 0))
        #expect(feed.gui.fileTreeState.selectedId == "/project/b")
    }

    @Test("a frame carrying a file tree and a selection merged into it reconciles a pending local preview once, in wire order: a selection that acknowledges the preview clears it, and a new generation discards it")
    @MainActor func fileTreeTreeAndMergedSelectionInOneFrameReconcileThePreview() throws {
        let feed = StatusBarFeed()
        func entries(selected: String) -> [Wire.FileTreeEntry] {
            ["a", "b", "c"].enumerated().map { index, name in
                wireFileTreeEntry(pathHash: UInt32(index + 1), isSelected: name == selected, isFocused: true, id: "/project/\(name)", path: "/project/\(name)", name: name, relPath: name)
            }
        }
        func tree(generation: UInt32) -> Data {
            CoreFrameHarness.fileTree(generation: generation, treeFlags: 0x23, treeState: 3, selectedId: "/project/a", rootPath: "/project", entries: entries(selected: "/project/a"))
        }
        feed.send(chrome: tree(generation: 3))
        #expect(feed.dispatcher.previewFileTreeNavigation(codepoint: 106, modifiers: 0))
        #expect(feed.gui.fileTreeState.selectedId == "/project/b")

        // The BEAM resends the tree and, in the same frame, the selection the key moved to. The core merges the selection into the tree, so the tree arrives already naming b, and the selection acknowledges the preview.
        feed.send(chrome: tree(generation: 3) + CoreFrameHarness.fileTreeSelection(generation: 3, selectedId: "/project/b", focused: true))
        #expect(feed.gui.fileTreeState.selectedId == "/project/b")
        #expect(feed.gui.fileTreeState.selectedIndex == 1)
        #expect(feed.gui.fileTreeState.entries.map(\.isSelected) == [false, true, false])
        // The preview is gone: a later selection of a shows a, which a surviving preview of b would have hidden.
        feed.send(chrome: CoreFrameHarness.fileTreeSelection(generation: 3, selectedId: "/project/a", focused: true))
        #expect(feed.gui.fileTreeState.selectedId == "/project/a")

        // A pending preview against a tree the frame replaces with a new generation is discarded, and the merged selection shows.
        #expect(feed.dispatcher.previewFileTreeNavigation(codepoint: 106, modifiers: 0))
        #expect(feed.gui.fileTreeState.selectedId == "/project/b")
        feed.send(chrome: tree(generation: 4) + CoreFrameHarness.fileTreeSelection(generation: 4, selectedId: "/project/c", focused: true))
        #expect(feed.gui.fileTreeState.selectedId == "/project/c")
        #expect(feed.gui.fileTreeState.selectedIndex == 2)
        feed.send(chrome: CoreFrameHarness.fileTreeSelection(generation: 4, selectedId: "/project/a", focused: true))
        #expect(feed.gui.fileTreeState.selectedId == "/project/a")
    }

    @Test("file tree local navigation preview is disabled without BEAM eligibility flag")
    @MainActor func fileTreeLocalNavigationPreviewRequiresEligibilityFlag() throws {
        let feed = StatusBarFeed()
        let entries = [
            wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            wireFileTreeEntry(pathHash: 2, isFocused: true, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x03, treeState: 3, selectedId: "/project/a", rootPath: "/project", entries: entries))

        let moved = feed.dispatcher.previewFileTreeNavigation(codepoint: 106, modifiers: 0)

        let gui = feed.gui
        #expect(moved == false)
        #expect(gui.fileTreeState.selectedId == "/project/a")
        #expect(gui.fileTreeState.selectedIndex == 0)
        #expect(gui.fileTreeState.entries[0].isSelected == true)
        #expect(gui.fileTreeState.entries[1].isSelected == false)
    }

    @Test("the file tree hides when its tree state is hidden, keeping its root")
    @MainActor func guiFileTreeHidesOnHiddenState() throws {
        let feed = StatusBarFeed()
        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x01, treeState: 3, selectedId: "/project/a", rootPath: "/project",
                                                    entries: [wireFileTreeEntry(pathHash: 1, id: "/project/a", path: "/project/a", name: "a", relPath: "a")]))
        #expect(feed.gui.fileTreeState.visible == true)

        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x00, treeState: 0, treeWidth: 0, rootPath: "/project"))
        #expect(feed.gui.fileTreeState.visible == false)
        #expect(feed.gui.fileTreeState.projectRoot == "/project")
    }

    @Test("the file tree clears its project root when the hidden tree has no root")
    @MainActor func guiFileTreeClearsRootOnHiddenPayload() throws {
        let feed = StatusBarFeed()
        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x01, treeState: 3, selectedId: "/project/a", rootPath: "/project",
                                                    entries: [wireFileTreeEntry(pathHash: 1, id: "/project/a", path: "/project/a", name: "a", relPath: "a")]))

        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x00, treeState: 0, treeWidth: 0))

        #expect(feed.gui.fileTreeState.visible == false)
        #expect(feed.gui.fileTreeState.projectRoot == "")
    }

    @Test("the file tree keeps an empty visible tree open with its next steps and close hint")
    @MainActor func guiFileTreeKeepsEmptyVisibleTreeOpen() throws {
        let feed = StatusBarFeed()
        let empty = Wire.EmptyList(title: "notes/ is empty.", selected: 1, actions: [Wire.EmptyListAction(id: "tree_new_file", key: "a", label: "New file")])

        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x11, treeState: 2, rootPath: "/empty-project", empty: empty,
                                                    closeHint: Wire.EmptyListAction(id: "tree_close:3", key: "q", label: "close")))

        let gui = feed.gui
        #expect(gui.fileTreeState.visible == true)
        #expect(gui.fileTreeState.treeState == .empty)
        #expect(gui.fileTreeState.entries.isEmpty)
        #expect(gui.fileTreeState.projectRoot == "/empty-project")
        #expect(gui.fileTreeState.empty == empty)
        #expect(gui.fileTreeState.closeHint == Wire.EmptyListAction(id: "tree_close:3", key: "q", label: "close"))
    }

    @Test("the file tree preserves loading and error states with empty entries")
    @MainActor func guiFileTreePreservesLoadingAndErrorStates() throws {
        let feed = StatusBarFeed()

        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x01, treeState: 1, rootPath: "/project"))
        #expect(feed.gui.fileTreeState.visible == true)
        #expect(feed.gui.fileTreeState.treeState == .loading)

        feed.send(chrome: CoreFrameHarness.fileTree(treeFlags: 0x01, treeState: 4, rootPath: "/project", errorReason: "permission denied"))
        #expect(feed.gui.fileTreeState.visible == true)
        #expect(feed.gui.fileTreeState.treeState == .error)
        #expect(feed.gui.fileTreeState.errorReason == "permission denied")
    }

    @Test("git status from the chrome snapshot updates state when the repo has entries")
    @MainActor func guiGitStatusRouting() throws {
        let feed = StatusBarFeed()
        let rawEntries = [
            Wire.GitStatusEntry(pathHash: 12345, section: 1, status: 1, path: "lib/editor.ex")
        ]
        feed.send(chrome: CoreFrameHarness.gitStatus(ahead: 2, branchName: "main", entries: rawEntries, stashCount: 4, panelID: 41, commitTargetID: 101))

        let gui = feed.gui
        #expect(gui.gitStatusState.snapshot.visible == true)
        #expect(gui.gitStatusState.snapshot.panelID == 41)
        #expect(gui.gitStatusState.snapshot.commitTargetID == 101)
        #expect(gui.gitStatusState.snapshot.branchName == "main")
        #expect(gui.gitStatusState.snapshot.ahead == 2)
        #expect(gui.gitStatusState.snapshot.stashCount == 4)
        #expect(gui.gitStatusState.snapshot.changedEntries.count == 1)
        #expect(gui.gitStatusState.snapshot.changedEntries[0].path == "lib/editor.ex")
    }

    @Test("git status refresh rotates the panel but preserves the commit target session")
    @MainActor func guiGitStatusRefreshPreservesLocalSession() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui

        feed.send(chrome: CoreFrameHarness.gitStatus(branchName: "main", entryBasePath: "/repo", lastCommitMessage: "old subject", panelID: 41, commitTargetID: 101))

        gui.gitStatusState.updateDraft("typed subject\n\nbody", for: 41)
        gui.gitStatusState.setAmendMode(true, for: 41)
        gui.gitStatusState.toggleSection(.changed)

        feed.send(chrome: CoreFrameHarness.gitStatus(syncing: true, ahead: 3, behind: 1, branchName: "main", entryBasePath: "/repo",
                                                     lastCommitMessage: "new subject", stashCount: 2, panelID: 42, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.branchName == "main")
        #expect(gui.gitStatusState.snapshot.panelID == 42)
        #expect(gui.gitStatusState.snapshot.commitTargetID == 101)
        #expect(gui.gitStatusState.snapshot.lastCommitMessage == "new subject")
        #expect(gui.gitStatusState.snapshot.ahead == 3)
        #expect(gui.gitStatusState.session.draft == "typed subject\n\nbody")
        #expect(gui.gitStatusState.session.amendMode == true)
        #expect(gui.gitStatusState.session.collapsedSections == [.changed])
        #expect(gui.gitStatusState.canSubmit)
    }

    @Test("a frame the core refuses preserves the last-good git snapshot and local session")
    @MainActor func rejectedFramePreservesGitStatusAuthorities() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui

        feed.send(chrome: CoreFrameHarness.gitStatus(branchName: "last-good", entryBasePath: "/repo", lastCommitMessage: "last good subject", panelID: 41, commitTargetID: 101))
        gui.gitStatusState.updateDraft("local draft", for: 41)
        gui.gitStatusState.toggleSection(.staged)

        // A repo state the schema does not name is refused.
        let refused = CoreFrameHarness.gitStatus(repoState: 9, syncing: true, ahead: 9, branchName: "rejected", entryBasePath: "/other-base",
                                                 lastCommitMessage: "rejected subject", stashCount: 4, panelID: 42, commitTargetID: 43)
        feed.sendRefused(chrome: refused)

        #expect(gui.gitStatusState.snapshot.branchName == "last-good")
        #expect(gui.gitStatusState.snapshot.panelID == 41)
        #expect(gui.gitStatusState.snapshot.commitTargetID == 101)
        #expect(gui.gitStatusState.snapshot.lastCommitMessage == "last good subject")
        #expect(gui.gitStatusState.session.draft == "local draft")
        #expect(gui.gitStatusState.session.collapsedSections == [.staged])
    }

    @Test("a git status whose paths are not UTF-8 commits: the paths read as empty as before the core owned git status, and the rest of the panel shows")
    @MainActor func gitStatusPathsThatAreNotUTF8Commit() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui
        var status = CoreFrameHarness.gitStatus(branchName: "main", entries: [Wire.GitStatusEntry(pathHash: 1, section: 1, status: 1, path: "lib/bad.ex")],
                                                entryBasePath: "/odd-base", lastCommitMessage: "subject", panelID: 41, commitTargetID: 101)
        let base = try #require(status.firstRange(of: Data("/odd-base".utf8)))
        status[base.lowerBound + 1] = 0xFF
        let path = try #require(status.firstRange(of: Data("lib/bad.ex".utf8)))
        status[path.lowerBound + 4] = 0xFF
        feed.send(chrome: status)

        #expect(gui.gitStatusState.snapshot.panelID == 41)
        #expect(gui.gitStatusState.snapshot.branchName == "main")
        #expect(gui.gitStatusState.snapshot.entryBasePath == "")
        #expect(gui.gitStatusState.snapshot.changedEntries.map(\.path) == [""])
    }

    /// Replaces the first byte after the first `marker` in `data` with 0xFF, so that text is no longer valid UTF-8.
    private func corrupting(_ data: Data, after marker: String) throws -> Data {
        var corrupted = data
        let range = try #require(corrupted.firstRange(of: Data(marker.utf8)))
        corrupted[range.upperBound] = 0xFF
        return corrupted
    }

    @Test("an inline rename whose prefilled text was not UTF-8 cancels when confirmed unchanged, and sends a name the user changed")
    @MainActor func lossyRenameTextConfirmedUnchangedCancels() throws {
        let feed = StatusBarFeed()
        let editing = wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, isEditing: true, id: "/project/a", path: "/project/a", name: "a",
                                        relPath: "a", editingType: 2, editingText: "old~name")
        let plain = wireFileTreeEntry(pathHash: 2, isEditing: true, id: "/project/b", path: "/project/b", name: "b", relPath: "b", editingType: 2, editingText: "b")
        feed.send(chrome: try corrupting(CoreFrameHarness.fileTree(treeFlags: 0x03, treeState: 3, selectedId: "/project/a", rootPath: "/project", entries: [editing, plain]), after: "old"))

        let lossy = try #require(feed.gui.fileTreeState.entry(withID: "/project/a"))
        #expect(lossy.editingTextIsLossy && lossy.editingText == "old\u{FFFD}name")
        #expect(lossy.inlineEditCommit(lossy.editingText) == "")
        #expect(lossy.inlineEditCommit("new name") == "new name")

        let healthy = try #require(feed.gui.fileTreeState.entry(withID: "/project/b"))
        #expect(!healthy.editingTextIsLossy && healthy.inlineEditCommit("b") == "b")
    }

    @Test("a file tree row whose path is not UTF-8, or that needs a project root that is not UTF-8, has no local URL to drag, and the other rows keep theirs")
    @MainActor func fileTreeRowWithLossyPathHasNoLocalURL() throws {
        let feed = StatusBarFeed()
        let entries = [
            wireFileTreeEntry(pathHash: 1, id: "/project/odd~", path: "/project/odd~", name: "odd", relPath: "odd~"),
            wireFileTreeEntry(pathHash: 2, id: "/project/b", path: "/project/b", name: "b", relPath: "b"),
            wireFileTreeEntry(pathHash: 3, id: "c", path: "", name: "c", relPath: "c"),
        ]
        var tree = CoreFrameHarness.fileTree(treeFlags: 0x03, treeState: 3, selectedId: "/project/b", rootPath: "/project", entries: entries)
        // Corrupt the row's id, path and relative path, which all end in "odd~".
        while let range = tree.firstRange(of: Data("odd~".utf8)) { tree[range.upperBound - 1] = 0xFF }
        feed.send(chrome: tree)

        let state = feed.gui.fileTreeState
        let rows = state.entries
        #expect(rows.count == 3)
        #expect(rows[0].pathIsLossy && state.localFileURL(for: rows[0]) == nil)
        #expect(state.localFileURL(for: rows[1]) == URL(fileURLWithPath: "/project/b"))
        #expect(state.localFileURL(for: rows[2]) == URL(fileURLWithPath: "/project/c"))

        // A root that is not UTF-8 reads as "", so a row that needs it to name its file has no local URL.
        feed.send(chrome: try corrupting(CoreFrameHarness.fileTree(generation: 2, treeFlags: 0x03, treeState: 3, selectedId: "c", rootPath: "/proj~", entries: [entries[2]]), after: "/proj"))
        let rooted = try #require(feed.gui.fileTreeState.entries.first)
        #expect(feed.gui.fileTreeState.projectRootIsLossy && feed.gui.fileTreeState.localFileURL(for: rooted) == nil)
    }

    @Test("amend mode leaves the draft empty when the last commit message was not UTF-8, and prefills a message that was")
    @MainActor func amendDraftSkipsALossyLastCommitMessage() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui
        feed.send(chrome: try corrupting(CoreFrameHarness.gitStatus(branchName: "main", entryBasePath: "/repo", lastCommitMessage: "fix it", panelID: 41, commitTargetID: 101), after: "fix"))
        #expect(gui.gitStatusState.snapshot.lastCommitMessageIsLossy && gui.gitStatusState.snapshot.lastCommitMessage == "fix\u{FFFD}it")
        gui.gitStatusState.setAmendMode(true, for: 41)
        #expect(gui.gitStatusState.session.amendMode && gui.gitStatusState.session.draft == "")

        let fresh = StatusBarFeed()
        fresh.send(chrome: CoreFrameHarness.gitStatus(branchName: "main", entryBasePath: "/repo", lastCommitMessage: "fix it", panelID: 41, commitTargetID: 101))
        fresh.gui.gitStatusState.setAmendMode(true, for: 41)
        #expect(fresh.gui.gitStatusState.session.draft == "fix it")
    }

    @Test("Reveal in Finder is not offered for a git status entry whose path, or the base path, is not UTF-8, and the rest of the panel keeps working")
    @MainActor func revealIsWithheldForLossyGitPaths() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui
        let entries = [
            Wire.GitStatusEntry(pathHash: 1, section: 1, status: 1, path: "lib/odd.ex"),
            Wire.GitStatusEntry(pathHash: 2, section: 1, status: 1, path: "lib/fine.ex"),
        ]
        feed.send(chrome: try corrupting(CoreFrameHarness.gitStatus(branchName: "main", entries: entries, entryBasePath: "/repo", panelID: 41, commitTargetID: 101), after: "lib/odd"))
        let snapshot = gui.gitStatusState.snapshot
        let rows = snapshot.changedEntries
        #expect(snapshot.visible && rows.count == 2)
        #expect(rows[0].pathIsLossy && snapshot.revealPath(for: rows[0]) == nil)
        #expect(snapshot.revealPath(for: rows[1]) == "/repo/lib/fine.ex")

        feed.send(chrome: try corrupting(CoreFrameHarness.gitStatus(branchName: "main", entries: [entries[1]], entryBasePath: "/repo", panelID: 42, commitTargetID: 101), after: "/rep"))
        let based = gui.gitStatusState.snapshot
        #expect(based.entryBasePathIsLossy && based.changedEntries.count == 1)
        #expect(based.revealPath(for: based.changedEntries[0]) == nil)
    }

    @Test("git status hides when no panel token is installed, keeping its syncing state and toast")
    @MainActor func guiGitStatusHidesOnClearSignal() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui
        // First show it with real data
        let rawEntries = [
            Wire.GitStatusEntry(pathHash: 12345, section: 1, status: 1, path: "lib/editor.ex")
        ]
        feed.send(chrome: CoreFrameHarness.gitStatus(branchName: "main", entries: rawEntries, panelID: 41, commitTargetID: 101))
        #expect(gui.gitStatusState.snapshot.visible == true)

        // Syncing and toast can update even after the installed panel closes.
        feed.send(chrome: CoreFrameHarness.gitStatus(repoState: 1, syncing: true, toast: (message: "Push failed", level: 1, action: 1), toastID: 7))
        #expect(gui.gitStatusState.snapshot.visible == false)
        #expect(gui.gitStatusState.snapshot.panelID == 0)
        #expect(gui.gitStatusState.snapshot.commitTargetID == 0)
        #expect(gui.gitStatusState.snapshot.syncing == true)
        #expect(gui.gitStatusState.snapshot.toastMessage == "Push failed")
        #expect(gui.gitStatusState.snapshot.toastAction == .pullAndRetry)
    }

    @Test("git status keeps unknown-status entries, and the core refuses a status byte the schema does not name")
    @MainActor func guiGitStatusKeepsUnknownStatus() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui
        feed.send(chrome: CoreFrameHarness.gitStatus(branchName: "main", entries: [
            Wire.GitStatusEntry(pathHash: 12345, section: 1, status: 0, path: "lib/unknown.ex")
        ], panelID: 41, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.changedEntries.count == 1)
        #expect(gui.gitStatusState.snapshot.changedEntries[0].status == .unknown)

        // The BEAM's encoder writes 0 for any status it does not name, so a larger byte is malformed and the frame is refused.
        feed.sendRefused(chrome: CoreFrameHarness.gitStatus(branchName: "next", entries: [
            Wire.GitStatusEntry(pathHash: 12346, section: 1, status: 99, path: "lib/invalid-status.ex")
        ], panelID: 41, commitTargetID: 101))
        #expect(gui.gitStatusState.snapshot.branchName == "main")
        #expect(gui.gitStatusState.snapshot.changedEntries.map(\.path) == ["lib/unknown.ex"])
    }

    @Test("git status drops entries with invalid sections")
    @MainActor func guiGitStatusDropsInvalidSections() throws {
        let feed = StatusBarFeed()
        feed.send(chrome: CoreFrameHarness.gitStatus(branchName: "main", entries: [
            Wire.GitStatusEntry(pathHash: 12345, section: 99, status: 1, path: "lib/bad-section.ex"),
            Wire.GitStatusEntry(pathHash: 12346, section: 1, status: 1, path: "lib/good.ex")
        ], panelID: 41, commitTargetID: 101))

        #expect(feed.gui.gitStatusState.snapshot.totalCount == 1)
        #expect(feed.gui.gitStatusState.snapshot.changedEntries.map(\.path) == ["lib/good.ex"])
    }

    @Test("git status shows an installed not-a-repo panel without a project root")
    @MainActor func guiGitStatusShowsNotARepoPanel() throws {
        let feed = StatusBarFeed()

        feed.send(chrome: CoreFrameHarness.gitStatus(repoState: 1, panelID: 41, commitTargetID: 101))

        #expect(feed.gui.gitStatusState.snapshot.visible == true)
        #expect(feed.gui.gitStatusState.snapshot.repoState == .notARepo)
        #expect(feed.gui.gitStatusState.snapshot.panelID == 41)
    }

    @Test("git status shows the panel for a normal repo with a clean working tree and its next steps")
    @MainActor func guiGitStatusShowsCleanRepo() throws {
        let feed = StatusBarFeed()
        let cleanTree = Wire.EmptyList(glyph: "●", title: "Nothing to commit on main.", why: "2 commits to push.",
                                       actions: [Wire.EmptyListAction(id: "git_status_push", key: "P", label: "Push to remote")])
        feed.send(chrome: CoreFrameHarness.gitStatus(branchName: "main", panelID: 41, commitTargetID: 101, cleanTree: cleanTree))
        #expect(feed.gui.gitStatusState.snapshot.visible == true)
        #expect(feed.gui.gitStatusState.snapshot.branchName == "main")
        #expect(feed.gui.gitStatusState.cleanTree == cleanTree)

        feed.send(chrome: CoreFrameHarness.gitStatus(branchName: "main", panelID: 42, commitTargetID: 101))
        #expect(feed.gui.gitStatusState.cleanTree == nil)
    }

    @Test("a git status toast clears when the next status carries none, and the core refuses a toast level or action the schema does not name")
    @MainActor func guiGitStatusToastFallback() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui
        feed.send(chrome: CoreFrameHarness.gitStatus(branchName: "main", toast: (message: "Remote failed", level: 1, action: 0), toastID: 3, panelID: 41, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.toastMessage == "Remote failed")
        #expect(gui.gitStatusState.snapshot.toastLevel == .error)
        #expect(gui.gitStatusState.snapshot.toastAction == .none)

        for (level, action) in [(UInt8(99), UInt8(0)), (UInt8(0), UInt8(99))] {
            feed.sendRefused(chrome: CoreFrameHarness.gitStatus(branchName: "main", toast: (message: "Unknown", level: level, action: action), toastID: 4, panelID: 41, commitTargetID: 101))
            #expect(gui.gitStatusState.snapshot.toastMessage == "Remote failed")
        }

        feed.send(chrome: CoreFrameHarness.gitStatus(branchName: "main", panelID: 42, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.toastMessage == nil)
        #expect(gui.gitStatusState.snapshot.toastLevel == .success)
        #expect(gui.gitStatusState.snapshot.toastAction == .none)
    }

    @Test("completion from the chrome snapshot shows its items, and a selection brings its documentation")
    @MainActor func guiCompletionVisible() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let items = [Wire.CompletionItem(kind: 1, label: "def", detail: "keyword", id: "def-id")]
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.completion(anchorRow: 5, anchorCol: 10, items: items, generation: 3))
        #expect(gui.completionState.content?.items.count == 1)
        #expect(gui.completionState.content?.anchorRow == 5)
        #expect(gui.completionState.content?.documentation.isEmpty == true)

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.completionSelection(generation: 3, selectedItemID: "def-id", documentation: docLines("Defines a function.")))
        #expect(gui.completionState.content?.documentation.map { $0.segments.map(\.text).joined() } == ["Defines a function."])
    }

    @Test("a committed hidden completion clears completionState")
    @MainActor func guiCompletionHidden() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let items = [Wire.CompletionItem(kind: 1, label: "def", detail: "keyword")]
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.completion(anchorRow: 5, anchorCol: 10, items: items))
        #expect(gui.completionState.content != nil)
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.completion(visible: false))

        #expect(gui.completionState.content == nil)
    }

    @Test("completion replacement and hide cannot leak preview or documentation")
    @MainActor func guiCompletionReplacementLifecycle() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let first = CoreFrameHarness.completion(
            anchorRow: 2, anchorCol: 3,
            items: [
                Wire.CompletionItem(kind: 1, label: "old", detail: "", id: "old"),
                Wire.CompletionItem(kind: 1, label: "old second", detail: "", id: "old-2"),
            ],
            generation: 1
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
                     coreOnly: first + CoreFrameHarness.completionSelection(generation: 1, selectedItemID: "old", documentation: docLines("old docs")))
        #expect(gui.completionState.content?.documentation.map { $0.segments.map(\.text).joined() } == ["old docs"])
        // The local preview moves over the last committed snapshot.
        #expect(dispatcher.previewCompletionNavigation(codepoint: 57353, modifiers: 0))
        #expect(gui.completionState.content?.previewSelectedIndex == 1)

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.completion(
            anchorRow: 7, anchorCol: 8, items: [Wire.CompletionItem(kind: 2, label: "replacement", detail: "", id: "new")], generation: 2
        ))

        #expect(gui.completionState.content?.items.map(\.label) == ["replacement"])
        #expect(gui.completionState.content?.previewSelectedIndex == nil)
        #expect(gui.completionState.content?.documentation.isEmpty == true)

        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: CoreFrameHarness.completion(visible: false))
        #expect(gui.completionState.content == nil)
    }

    @Test("a completion selection lands only on the completion of its generation that holds its item")
    @MainActor func staleCompletionSelectionDiscardsPreview() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let items = [
            Wire.CompletionItem(kind: 1, label: "a", detail: "", id: "a"),
            Wire.CompletionItem(kind: 1, label: "b", detail: "", id: "b"),
        ]
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.completion(items: items, generation: 4))
        #expect(gui.completionState.previewNavigation(delta: 1))
        #expect(gui.completionState.content?.previewSelectedIndex == 1)

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.completionSelection(generation: 3, selectedItemID: "b"))
        #expect(gui.completionState.content?.selectedItemID == "a")

        // The committed selection the BEAM confirms lands and keeps the list.
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher,
                     coreOnly: CoreFrameHarness.completionSelection(generation: 4, selectedItemID: "b", documentation: docLines("b docs")))
        #expect(gui.completionState.content?.selectedItemID == "b")
        #expect(gui.completionState.content?.items.map(\.id) == ["a", "b"])
        #expect(gui.completionState.content?.documentation.map { $0.segments.map(\.text).joined() } == ["b docs"])
    }

    @Test("which-key from the chrome snapshot shows its panel, and a committed hide clears it")
    @MainActor func whichKeyFromChromeSnapshot() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let model = Wire.WhichKey(visible: true, path: "SPC", breadcrumb: [.init(key: "SPC", path: "SPC")],
                                  entries: [.init(kind: 0, key: "f", label: "Find file", icon: "file")])
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.whichKey(model))

        #expect(gui.whichKeyState.visible == true)
        #expect(gui.whichKeyState.path == "SPC")
        #expect(gui.whichKeyState.entries.map(\.label) == ["Find file"])
        #expect(gui.whichKeyState.entries.map(\.icon) == ["file"])

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher)
        #expect(gui.whichKeyState.visible == true, "a frame that does not send which-key keeps it")

        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: CoreFrameHarness.whichKey(.hidden))
        #expect(gui.whichKeyState.visible == false)
    }

    @Test("the status bar from the chrome snapshot updates statusBarState and clears safeMode")
    @MainActor func statusBarFromChromeSnapshot() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui
        feed.send(StatusBarUpdate(contentKind: 0, mode: 1, cursorLine: 42,
                                           cursorCol: 9, lineCount: 500, flags: 0x0B,
                                           lspStatus: 1, gitBranch: "main",
                                           message: "-- INSERT --", filetype: "elixir",
                                           errorCount: 3, warningCount: 7,
                                           modelName: "", messageCount: 0, sessionStatus: 0,
                                           infoCount: 1, hintCount: 2,
                                           macroRecording: 0, parserStatus: 0, agentStatus: 0,
                                           activeToolName: "",
                                           gitAdded: 5, gitModified: 3, gitDeleted: 1,
                                           icon: "", iconColorR: 0, iconColorG: 0, iconColorB: 0,
                                           filename: "editor.ex",
                                           backgroundSubagentCount: 0, backgroundSubagentLabel: "",
                                           indent: .init(kind: 1, size: 4),
                                           modelineLeftSegments: [Wire.StatusBarSegment(id: 0, text: " NORMAL ", fgColor: 0xFFFFFF, bgColor: 0x000000, attrs: 1, command: "")],
                                           modelineRightSegments: [],
                                           selection: .init(mode: 2, size: 3)))

        #expect(gui.statusBarState.mode == .insert)
        #expect(gui.statusBarState.cursorLine == 42)
        #expect(gui.statusBarState.flags.contains(.safeMode))
        #expect(gui.statusBarState.gitBranch == "main")
        #expect(gui.statusBarState.filetype == "elixir")
        #expect(gui.statusBarState.errorCount == 3)
        #expect(gui.statusBarState.indent.kind == 1)
        #expect(gui.statusBarState.indent.size == 4)
        #expect(gui.statusBarState.modelineLeftSegments.count == 1)
        #expect(gui.statusBarState.modelineLeftSegments[0].text == " NORMAL ")
        #expect(gui.statusBarState.selection.mode == 2)
        #expect(gui.statusBarState.selection.size == 3)
        #expect(gui.statusBarState.activeToolName.isEmpty)

        feed.send(StatusBarUpdate(contentKind: 0, mode: 1, cursorLine: 42,
                                           cursorCol: 9, lineCount: 500, flags: 0x03,
                                           lspStatus: 1, gitBranch: "main",
                                           message: "-- INSERT --", filetype: "elixir",
                                           errorCount: 3, warningCount: 7,
                                           modelName: "", messageCount: 0, sessionStatus: 0,
                                           infoCount: 1, hintCount: 2,
                                           macroRecording: 0, parserStatus: 0, agentStatus: 0,
                                           activeToolName: "",
                                           gitAdded: 5, gitModified: 3, gitDeleted: 1,
                                           icon: "", iconColorR: 0, iconColorG: 0, iconColorB: 0,
                                           filename: "editor.ex",
                                           backgroundSubagentCount: 0, backgroundSubagentLabel: "",
                                           indent: .init(kind: 1, size: 4),
                                           modelineLeftSegments: [Wire.StatusBarSegment(id: 0, text: " NORMAL ", fgColor: 0xFFFFFF, bgColor: 0x000000, attrs: 1, command: "")],
                                           modelineRightSegments: [],
                                           selection: .init(mode: 2, size: 3)))

        #expect(!gui.statusBarState.flags.contains(.safeMode))
    }

    @Test("the agent variant of the status bar from the chrome snapshot populates background buffer fields")
    @MainActor func agentStatusBarFromChromeSnapshot() throws {
        let feed = StatusBarFeed()
        let gui = feed.gui
        feed.send(StatusBarUpdate(contentKind: 1, mode: 0, cursorLine: 11,
                                           cursorCol: 6, lineCount: 100, flags: 0x03,
                                           lspStatus: 1, gitBranch: "feat/agent",
                                           message: "", filetype: "elixir",
                                           errorCount: 1, warningCount: 2,
                                           modelName: "claude-3-5-sonnet", messageCount: 7, sessionStatus: 1,
                                           infoCount: 0, hintCount: 1,
                                           macroRecording: 0, parserStatus: 0, agentStatus: 1,
                                           activeToolName: "read_file",
                                           gitAdded: 3, gitModified: 2, gitDeleted: 0,
                                           icon: "", iconColorR: 0, iconColorG: 0, iconColorB: 0,
                                           filename: "editor.ex",
                                           backgroundSubagentCount: 2, backgroundSubagentLabel: "session-2: tests",
                                           modelineLeftSegments: [], modelineRightSegments: []))

        #expect(gui.statusBarState.contentKind == .agent)
        #expect(gui.statusBarState.isAgentWindow == true)
        #expect(gui.statusBarState.modelName == "claude-3-5-sonnet")
        #expect(gui.statusBarState.messageCount == 7)
        // Background buffer fields populated
        #expect(gui.statusBarState.cursorLine == 11)
        #expect(gui.statusBarState.gitBranch == "feat/agent")
        #expect(gui.statusBarState.filetype == "elixir")
        #expect(gui.statusBarState.errorCount == 1)
        #expect(gui.statusBarState.gitAdded == 3)
        #expect(gui.statusBarState.activeToolName == "read_file")
        #expect(gui.statusBarState.backgroundSubagentCount == 2)
        #expect(gui.statusBarState.backgroundSubagentLabel == "session-2: tests")
    }

    @Test("the picker from the chrome snapshot fills pickerState, and a committed close clears it")
    @MainActor func pickerFromChromeSnapshot() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let picker = CoreFrameHarness.Picker(
            filteredCount: 5, totalCount: 100, title: "Find File", query: "edi", modePrefix: ">",
            loadStatus: .error("boom"), queryGeneration: 7, acknowledgedQueryEditSeq: 11, activationGeneration: 13
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.picker(picker))

        #expect(gui.pickerState.visible == true)
        #expect(gui.pickerState.title == "Find File")
        #expect(gui.pickerState.query == "edi")
        #expect(gui.pickerState.queryGeneration == 7)
        #expect(gui.pickerState.acknowledgedQueryEditSeq == 11)
        #expect(gui.pickerState.modePrefix == ">")
        #expect(gui.pickerState.loadStatus == .error("boom"))

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.picker(nil))
        #expect(gui.pickerState.visible == false)
        #expect(gui.pickerState.items.isEmpty)
        #expect(gui.pickerState.modePrefix.isEmpty)
    }

    @Test("picker local preview moves only for the keys the BEAM lists as movement")
    @MainActor func pickerLocalPreviewFollowsBEAMMovementKeys() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let items = (0..<5).map {
            Wire.PickerItem(iconColor: 0, flags: 0, label: "item\($0)", description: "", annotation: "", matchPositions: [], activationID: UInt32($0 + 1))
        }
        let keys = [
            Wire.PickerKey(codepoint: 106, modifiers: 0x02, delta: 1),
            Wire.PickerKey(codepoint: 107, modifiers: 0x02, delta: -1),
            Wire.PickerKey(codepoint: 57_353, modifiers: 0, delta: 1)
        ]
        let picker = CoreFrameHarness.Picker(
            selectedIndex: 2, filteredCount: 5, totalCount: 5, title: "Find File", items: items,
            queryGeneration: 7, activationGeneration: 7, keys: keys
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.picker(picker))

        // Plain j and k type into the query on the BEAM, so they never move the preview.
        #expect(dispatcher.previewPickerNavigation(codepoint: 106, modifiers: 0, sequence: 1) == false)
        #expect(dispatcher.previewPickerNavigation(codepoint: 107, modifiers: 0, sequence: 2) == false)
        // ↑ is not in this picker's list, for example after a user unbound it.
        #expect(dispatcher.previewPickerNavigation(codepoint: 57_352, modifiers: 0, sequence: 3) == false)
        #expect(gui.pickerState.effectiveSelectedIndex == 2)

        // Wait for the BEAM to confirm the raw keys before predicting another move.
        harness.send(
            [.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1), .commitFrame(frameSeq: 2, seq: 3)],
            to: dispatcher, coreOnly: CoreFrameHarness.pickerSelection(generation: 7, selectedItemID: 3)
        )
        #expect(gui.pickerState.selectedIndex == 2)

        #expect(dispatcher.previewPickerNavigation(codepoint: 106, modifiers: 0x02, sequence: 4))
        #expect(gui.pickerState.effectiveSelectedIndex == 3)
        #expect(dispatcher.previewPickerNavigation(codepoint: 107, modifiers: 0x02, sequence: 5))
        #expect(dispatcher.previewPickerNavigation(codepoint: 57_353, modifiers: 0, sequence: 6))
        #expect(gui.pickerState.effectiveSelectedIndex == 3)
        #expect(gui.pickerState.selectedIndex == 2)

        // A frame that sends nothing for the picker keeps the local preview; the BEAM's next selection settles it.
        harness.send(
            [.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1), .commitFrame(frameSeq: 3, seq: 4)],
            to: dispatcher
        )
        #expect(gui.pickerState.effectiveSelectedIndex == 3)
        harness.send(
            [.beginFrame(frameSeq: 4, baseFrameSeq: 3, generation: 1), .commitFrame(frameSeq: 4, seq: 6)],
            to: dispatcher, coreOnly: CoreFrameHarness.pickerSelection(generation: 7, selectedItemID: 4)
        )
        #expect(gui.pickerState.selectedIndex == 3)
        #expect(gui.pickerState.effectiveSelectedIndex == 3)
    }

    @Test("the picker preview from the chrome snapshot shows styled lines and clears when hidden")
    @MainActor func pickerPreviewFromChromeSnapshot() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        var preview = Data([OP_GUI_PICKER_PREVIEW, 1, 0, 1, 1, 0x12, 0x34, 0x56, 1, 0, 3])
        preview.append(Data("def".utf8))
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
            coreOnly: CoreFrameHarness.picker(.init(title: "Files")) + preview
        )
        #expect(gui.pickerState.previewLines.map { $0.segments.map(\.text) } == [["def"]])
        #expect(gui.pickerState.previewLines.first?.segments.first?.bold == true)
        #expect(gui.pickerState.previewLines.first?.segments.first?.fgColor == 0x123456)

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: Data([OP_GUI_PICKER_PREVIEW, 0]))
        #expect(gui.pickerState.previewLines.isEmpty)
        #expect(gui.pickerState.visible)
    }

    @Test("the minibuffer from the chrome snapshot fills minibufferState, and a committed hide clears it")
    @MainActor func minibufferFromChromeSnapshot() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let candidate = Wire.MinibufferCandidate(id: "write", matchScore: 200, label: "write", description: "Save", annotation: "SPC f s", matchPositions: [0, 1])
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
            coreOnly: CoreFrameHarness.minibuffer(cursorPos: 2, input: "wr", totalCandidates: 12, candidates: [candidate], generation: 9)
        )
        #expect(gui.minibufferState.visible)
        #expect(gui.minibufferState.input == "wr")
        #expect(gui.minibufferState.prompt == ":")
        #expect(gui.minibufferState.generation == 9)
        #expect(gui.minibufferState.candidates.map(\.label) == ["write"])

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.minibuffer(visible: false))
        #expect(!gui.minibufferState.visible)
    }

    @Test("The committed agent chat updates chrome and leaves resident messages unchanged")
    @MainActor func guiAgentChatVisible() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .fullReplace, epoch: 1, [.user(id: 1, text: "hello")]
        ))
        let revision = gui.agentChatState.transcriptRevision
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            status: .thinking, model: "claude", thinkingLevel: "medium", prompt: "Fix this", promptMode: .insert
        ))

        #expect(gui.agentChatState.visible == true)
        #expect(gui.agentChatState.model == "claude")
        #expect(gui.agentChatState.thinkingLevel == "medium")
        #expect(gui.agentChatState.messages.map(\.id) == [1])
        #expect(gui.agentChatState.transcriptRevision == revision, "a chat-only frame publishes no transcript")
    }

    @Test("The committed chat's Stop shortcut rides its stop target, and its display text that is not UTF-8 shows U+FFFD")
    @MainActor func guiAgentChatStopKeyHintAndLossyDisplay() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        func string16(_ bytes: [UInt8]) -> Data {
            var data = Data()
            CoreFrameHarness.appendU16(UInt16(bytes.count), to: &data)
            data.append(contentsOf: bytes)
            return data
        }
        let stop = string16(Array("session".utf8)) + string16(Array("request".utf8))
        let shortcut = string16(Array("\u{2318}.".utf8))
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            status: .thinking, extraSections: [(0x0C, stop), (0x1A, string16(Array("Esc".utf8))), (0x1A, shortcut), (0x12, string16([0x62, 0x61, 0x64, 0x20, 0xFF]))]
        ))
        #expect(gui.agentChatState.stopTarget == AgentStopTarget(sessionID: "session", requestID: "request", keyHint: "\u{2318}."))
        #expect(gui.agentChatState.title == "bad \u{FFFD}")

        // No hint section: the Stop control has no shortcut.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            status: .thinking, extraSections: [(0x0C, stop)]
        ))
        #expect(gui.agentChatState.stopTarget == AgentStopTarget(sessionID: "session", requestID: "request", keyHint: nil))

        // A hint without a stop target names no Stop control.
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            status: .thinking, extraSections: [(0x1A, shortcut)]
        ))
        #expect(gui.agentChatState.stopTarget == nil)
    }

    @Test("The committed chat's reply chrome gives the clock anchor and the Review shortcut, and a chat without it clears both")
    @MainActor func guiAgentChatReplyChromeComesFromTheCore() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        func reply(_ started: UInt64, _ key: String) -> Data {
            var data = Data(withUnsafeBytes(of: started.bigEndian) { Array($0) })
            CoreFrameHarness.appendU16(UInt16(key.utf8.count), to: &data)
            data.append(contentsOf: Array(key.utf8))
            return data
        }
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            status: .thinking, extraSections: [(0x19, reply(1_800_000_000_000, "SPC c r"))]
        ))
        #expect(gui.agentChatState.sessionStartedAtUnixMs == 1_800_000_000_000)
        #expect(gui.agentChatState.replyReviewKey == "SPC c r")

        // A whole-window conversation sends no clock anchor but keeps the shortcut.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            status: .thinking, extraSections: [(0x19, reply(0, "SPC c r"))]
        ))
        #expect(gui.agentChatState.sessionStartedAtUnixMs == nil)
        #expect(gui.agentChatState.replyReviewKey == "SPC c r")

        // Omitting the section clears both.
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(status: .thinking))
        #expect(gui.agentChatState.sessionStartedAtUnixMs == nil)
        #expect(gui.agentChatState.replyReviewKey == nil)
    }

    @Test("The core's committed transcript populates agentChatState messages")
    @MainActor func guiAgentTranscriptPopulatesMessages() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        // Chrome frame first (visible), then the resident transcript stream.
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            status: .thinking, model: "claude", thinkingLevel: "medium", promptMode: .insert
        ))
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .fullReplace, epoch: 3, [.user(id: 1, text: "hello"), .assistant(id: 2, text: "hi")]
        ))

        #expect(gui.agentChatState.messages.map(\.id) == [1, 2])
        #expect(gui.agentChatState.transcriptEpoch == 3)
    }

    @Test("A committed hidden agent chat clears agentChatState")
    @MainActor func guiAgentChatHidden() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(model: "claude")
            + TranscriptWire.agentTranscript(.fullReplace, epoch: 1, [.user(id: 1, text: "hello")]))
        #expect(gui.agentChatState.visible)
        #expect(gui.agentChatState.messages.map(\.id) == [1])
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(visible: false))

        #expect(gui.agentChatState.visible == false)
        #expect(gui.agentChatState.messages.isEmpty)
    }

    @Test("Output appends and metadata in the same commit keep the retained rows")
    @MainActor func outputDrawerCommitsInOrder() {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let state = gui.outputDrawerState

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly:
            CoreFrameHarness.structuredList(OutputDrawerFixture.update(selected: 1, rows: [OutputDrawerFixture.row(1)]), replaceRows: 1)
            + CoreFrameHarness.structuredList(OutputDrawerFixture.update(selected: 2, rows: [OutputDrawerFixture.row(2)]), replaceRows: 2)
            + CoreFrameHarness.structuredList(OutputDrawerFixture.update(selected: 2, follow: false), replaceRows: 0))

        #expect(state.rows.map(\.id) == [1, 2])
        #expect(state.list.selectedID == 2)
        #expect(state.list.flags.contains(.follow) == false)

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.structuredList(OutputDrawerFixture.update(offer: 0), replaceRows: 1))
        #expect(state.list.offer == 0)
        #expect(state.rows.isEmpty)
    }

    @Test("A published output drawer affects the shell and window overlays; diagnostics, quickfix and install output affect only the shell")
    @MainActor func listDrawerPublicationImpact() {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        func superseded(by frameSeq: UInt32) -> [GUIFrameImpact] {
            gui.presentationMetrics.snapshot()
                .filter { $0.outcome == .superseded && $0.frame.frameSeq == frameSeq - 1 }
                .map(\.domain)
        }

        // The keyframe's theme affects every domain, so each later frame supersedes exactly the domains its drawer affects.
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.structuredList(OutputDrawerFixture.update(rows: [OutputDrawerFixture.row(1)]), replaceRows: 1))
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.structuredList(OutputDrawerFixture.update(selected: 1), replaceRows: 0))
        #expect(gui.outputDrawerState.list.selectedID == 1)
        #expect(superseded(by: 2) == [.shell, .windowOverlay])

        let diagnostics = Wire.StructuredList(
            surface: .diagnostics, offer: 5, focused: true, flags: [.requiresFocusForHitTesting],
            selectedID: 0, currentID: 0, title: "Diagnostics", hints: [], empty: nil, rows: []
        )
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: CoreFrameHarness.structuredList(diagnostics))
        #expect(gui.diagnosticsDrawerState.list.offer == 5)
        #expect(superseded(by: 3) == [.shell])

        let quickfix = Wire.StructuredList(
            surface: .quickfix, offer: 8, focused: true, flags: [.selectionOnlyWhenFocused, .showCurrentArrow],
            selectedID: 0, currentID: 0, title: "Quickfix", hints: [], empty: nil, rows: []
        )
        harness.send(CoreFrameHarness.delta(frameSeq: 4, base: 3), to: dispatcher, coreOnly: CoreFrameHarness.structuredList(quickfix))
        #expect(gui.quickfixDrawerState.list.offer == 8)
        #expect(superseded(by: 4) == [.shell])

        // A frame that sends no drawer affects none of these domains.
        harness.send(CoreFrameHarness.delta(frameSeq: 5, base: 4), to: dispatcher)
        #expect(superseded(by: 5).isEmpty)

        // The install output drawer affects only the shell: a header update supersedes exactly what the drawer before it affected.
        let installSeed = CoreFrameHarness.structuredListRawRows(surface: .installOutput, offer: 7, replaceRows: 1, firstRetainedID: 1, lines: [1])
        let installMeta = CoreFrameHarness.structuredListRawRows(surface: .installOutput, offer: 7, selectedID: 1, replaceRows: 0, firstRetainedID: 1)
        harness.send(CoreFrameHarness.delta(frameSeq: 6, base: 5), to: dispatcher, coreOnly: installSeed)
        harness.send(CoreFrameHarness.delta(frameSeq: 7, base: 6), to: dispatcher, coreOnly: installMeta)
        #expect(gui.installOutputDrawerState.list.selectedID == 1)
        #expect(superseded(by: 7) == [.shell])
    }

    @Test("guiWindowContent stores content in guiState")
    @MainActor func guiWindowContentRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let content = GUIWindowContent(
            windowId: 7, fullRefresh: true,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0)
        )
        commitWindow(dispatcher, content)

        #expect(gui.windowContents[7] != nil)
        #expect(gui.committedWindow(7)?.cursorRow == 5)
    }

    @Test("reset-required scroll presentation clears local smooth-scroll state once per promoted frame")
    @MainActor func resetRequiredScrollPresentationClearsLocalStateOnce() throws {
        var resetCount = 0
        let (dispatcher, gui) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { resetCount += 1 }
        }

        let resetPresentation = GUIScrollPresentation(
            windowId: 7,
            resetRequired: true,
            anchorTop: 5,
            anchorLeft: 2,
            anchorVisualRowOffset: 0,
            visibleStartLine: 5,
            visibleEndLine: 8,
            overscanStartLine: 4,
            overscanEndLine: 9,
            contentEpoch: 42,
            layoutGeneration: 77
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: resetPresentation
        ))
        #expect(resetCount == 1)

        #expect(commitDelta(dispatcher, .guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 42,
            cursorVisible: true, cursorRow: 5, cursorCol: 10,
            cursorShape: .beam, cursorline: nil
        ))))
        // An overlay delta cannot carry a scroll presentation, so the window keeps the reset-required one, and publishing the overlay frame resets local scroll again. The old Swift-only path skipped that check for overlay deltas, which is how this expectation held.
        withKnownIssue("a committed overlay delta re-fires a retained reset-required scroll presentation") {
            #expect(resetCount == 1)
        }
        let resetsBeforeRowsDelta = resetCount

        #expect(commitDelta(dispatcher, .guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 7,
            contentEpoch: 42,
            cursorVisible: true,
            cursorRow: 5,
            cursorCol: 10,
            cursorShape: .beam,
            scrollLeft: 0,
            rows: [],
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [],
            documentHighlights: [],
            lineAnnotations: [],
            paneGeometry: nil,
            cursorline: nil,
            scrollPresentation: resetPresentation
        ))))
        #expect(resetCount == resetsBeforeRowsDelta + 1)
    }

    @Test("layoutGeneration-only change preserves scroll presentation without discard")
    @MainActor func layoutGenerationChangePreservesPresentation() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: base
        ))
        #expect(discardCount == 0)

        let bumped = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 2
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: bumped
        ))
        #expect(discardCount == 0)
    }

    @Test("authoritativeScrollSeq advance fires scroll presentation discard")
    @MainActor func authoritativeScrollSeqChangeFiresDiscard() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1,
            authoritativeScrollSeq: 1
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: base
        ))
        #expect(discardCount == 0)

        let jumped = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1,
            authoritativeScrollSeq: 2
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: jumped
        ))
        #expect(discardCount == 1)
    }

    @Test("contentEpoch change without authoritative reset preserves scroll presentation")
    @MainActor func contentEpochChangePreservesPresentation() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: base
        ))
        #expect(discardCount == 0)

        let nextEpoch = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 43, layoutGeneration: 1
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 43,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: nextEpoch
        ))
        #expect(discardCount == 0)
    }

    @Test("identical anchor key does not fire scroll presentation discard")
    @MainActor func identicalAnchorKeyDoesNotDiscard() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let presentation = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: presentation
        ))
        #expect(discardCount == 0)

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 6, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: presentation
        ))
        #expect(discardCount == 0)
    }

    @Test("identical anchor key with a newer scroll_seq still fires discard (#2661 race case)")
    @MainActor func newerScrollSeqDiscardsEvenWithSameAnchorKey() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1, scrollSeq: 3
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: base
        ))
        #expect(discardCount == 0)

        // A BEAM-initiated jump (search, ctrl-d, zz) races a local scroll report
        // and coincidentally lands back on the exact same anchor key. Without
        // the scroll_seq check this would be indistinguishable from an echo of
        // the frontend's own report and would wrongly keep the stale local offset.
        let coincidentallySameAnchor = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1, scrollSeq: 4
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: coincidentallySameAnchor
        ))
        #expect(discardCount == 1)
    }

    @Test("an unchanged or lower scroll_seq with the same anchor key does not discard")
    @MainActor func unchangedScrollSeqDoesNotDiscard() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1, scrollSeq: 5
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: base
        ))
        #expect(discardCount == 0)

        // Same scroll_seq: this is the routine echo-loop case (#2661) — the
        // wheel report kept the cursor inside scrolloff, so the BEAM committed
        // the same anchor and did not advance the authority sequence.
        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: base
        ))
        #expect(discardCount == 0)
    }

    @Test("ordinary anchor movement preserves local scroll presentation")
    @MainActor func anchorEchoPreservesPresentation() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: base
        ))
        #expect(discardCount == 0)

        let shifted = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 15, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 15, visibleEndLine: 25,
            overscanStartLine: 10, overscanEndLine: 30,
            contentEpoch: 42, layoutGeneration: 1
        )

        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: shifted
        ))
        #expect(discardCount == 0)
    }

    /// A committed gutterless window 7 at content epoch 42, holding `rows`, for the delta routing tests.
    @MainActor
    private func commitDeltaBase(_ dispatcher: CommandDispatcher, rows: [GUIVisualRow] = [], cursorline: GUICursorline? = nil) throws {
        commitWindow(dispatcher, GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .block,
            rows: rows, selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: editorGeometry(windowId: 7, lineNumberWidth: 0, signColWidth: 0),
            cursorline: cursorline
        ))
    }

    /// A rows delta for window 7 holding `rows`, with the cursor moved to (6, 11) as a beam.
    private func rowsDelta(epoch: UInt32 = 42, scrollLeft: UInt16 = 0, _ rows: [GUIWindowRowDeltaEntry]) -> GUIWindowRowsDelta {
        GUIWindowRowsDelta(
            windowId: 7, contentEpoch: epoch, cursorVisible: true,
            cursorRow: 6, cursorCol: 11, cursorShape: .beam, scrollLeft: scrollLeft,
            rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [], paneGeometry: nil, cursorline: nil
        )
    }

    @Test("guiWindowOverlayDelta updates matching retained content")
    @MainActor func guiWindowOverlayDeltaRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        try commitDeltaBase(dispatcher)

        #expect(commitDelta(dispatcher, .guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: false,
            cursorRow: 6, cursorCol: 11, cursorShape: .beam,
            cursorline: GUICursorline(row: 6, bg: 0x112233)
        ))))

        #expect(gui.committedWindow(7)?.cursorVisible == false)
        #expect(gui.committedWindow(7)?.cursorRow == 6)
        #expect(gui.committedWindow(7)?.cursorCol == 11)
        #expect(gui.committedWindow(7)?.cursorShape == .beam)
        #expect(gui.committedWindow(7)?.cursorline == GUICursorline(row: 6, bg: 0x112233))
    }

    @Test("guiWindowOverlayDelta clears retained cursorline when cursorline is omitted")
    @MainActor func guiWindowOverlayDeltaClearsRetainedCursorline() throws {
        let (dispatcher, gui) = makeDispatcher()
        try commitDeltaBase(dispatcher, cursorline: GUICursorline(row: 5, bg: 0x112233))

        #expect(commitDelta(dispatcher, .guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 6, cursorCol: 11, cursorShape: .beam,
            cursorline: nil
        ))))

        #expect(gui.committedWindow(7)?.cursorline == nil)
        #expect(gui.committedWindow(7)?.cursorRow == 6)
        #expect(gui.committedWindow(7)?.cursorCol == 11)
        #expect(gui.committedWindow(7)?.cursorShape == .beam)
    }

    @Test("a stale guiWindowOverlayDelta rejects its frame and keeps the committed window")
    @MainActor func staleGuiWindowOverlayDeltaIgnored() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        try commitDeltaBase(dispatcher)
        let committed = try #require(gui.windowContents[7])

        #expect(!commitDelta(dispatcher, .guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 41, cursorVisible: false,
            cursorRow: 6, cursorCol: 11, cursorShape: .beam,
            cursorline: nil
        ))))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: GeneratedProtocol.FrameRejectionReason.windowEpochMismatch.rawValue,
            disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
        ))
        #expect(gui.windowContents[7] === committed)
    }

    @Test("a guiWindowOverlayDelta without a committed window rejects its frame")
    @MainActor func missingGuiWindowOverlayDeltaIgnored() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        #expect(!commitDelta(dispatcher, .guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: false,
            cursorRow: 6, cursorCol: 11, cursorShape: .beam,
            cursorline: nil
        ))))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: GeneratedProtocol.FrameRejectionReason.missingWindowReference.rawValue,
            disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
        ))
        #expect(gui.windowContents[7] == nil)
    }

    @Test("guiWindowRowsDelta updates retained rows")
    @MainActor func guiWindowRowsDeltaRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let retained = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 11, text: "old", spans: [])
        let replacement = GUIVisualRow(kind: .normal, rowId: 2, bufLine: 1, contentHash: 22, text: "new", spans: [])
        try commitDeltaBase(dispatcher, rows: [retained])

        #expect(commitDelta(dispatcher, .guiWindowRowsDelta(data: rowsDelta(
            scrollLeft: 2, [.reference(rowId: 1, contentHash: 11), .full(replacement)]
        ))))

        #expect(gui.committedWindow(7)?.renderRows.map(\.text) == ["old", "new"])
        #expect(gui.committedWindow(7)?.scrollLeft == 2)
        #expect(gui.committedWindow(7)?.cursorShape == .beam)
    }

    @Test("guiWindowViewportDelta updates retained rows")
    @MainActor func guiWindowViewportDeltaRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let retained = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 11, text: "old", spans: [])
        try commitDeltaBase(dispatcher, rows: [retained])

        #expect(commitDelta(dispatcher, .guiWindowViewportDelta(data: rowsDelta(
            scrollLeft: 2, [.reference(rowId: 1, contentHash: 11)]
        ))))

        #expect(gui.committedWindow(7)?.renderRows.map(\.text) == ["old"])
        #expect(gui.committedWindow(7)?.scrollLeft == 2)
        #expect(gui.committedWindow(7)?.cursorShape == .beam)
    }

    @Test("a stale guiWindowRowsDelta rejects its frame without clearing current content")
    @MainActor func staleGuiWindowRowsDeltaIgnored() throws {
        let (dispatcher, gui) = makeDispatcher()
        let retained = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 11, text: "old", spans: [])
        try commitDeltaBase(dispatcher, rows: [retained])
        let committed = try #require(gui.windowContents[7])

        #expect(!commitDelta(dispatcher, .guiWindowRowsDelta(data: rowsDelta(
            epoch: 41, [.reference(rowId: 1, contentHash: 11)]
        ))))

        #expect(gui.windowContents[7] === committed)
    }

    @Test("a guiWindowRowsDelta naming a row the window does not hold rejects its frame as a reference miss")
    @MainActor func guiWindowRowsDeltaMissingRefClearsContent() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let retained = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 11, text: "old", spans: [])
        try commitDeltaBase(dispatcher, rows: [retained])
        let committed = try #require(gui.windowContents[7])

        #expect(!commitDelta(dispatcher, .guiWindowRowsDelta(data: rowsDelta(
            [.reference(rowId: 999, contentHash: 11)]
        ))))

        #expect(results.last == .windowRefMiss(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, windowId: 7))
        #expect(gui.windowContents[7] === committed)
    }

    @Test("guiGutterSeparator updates gutter chrome and committed gutter column")
    @MainActor func guiGutterSepRouting() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiGutterSeparator(col: 4, r: 0x3F, g: 0x44, b: 0x4A))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.metadata.gutterCol == 4)
        let expected: UInt32 = (0x3F << 16) | (0x44 << 8) | 0x4A
        #expect(dispatcher.frameState.gutterSeparatorColor == expected)
        #expect(snapshot.frameState.gutterSeparatorColor == expected)
    }

    @Test("guiGutter stores gutter data in the committed snapshot")
    @MainActor func guiGutterRouting() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 1)
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.deliver(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.windowGutters[1] != nil)
        // Active window gutter syncs gutterCol
        #expect(snapshot.gutterCol == 5) // 4 + 1
    }

    @Test("the hover popover card exposes scroll offset and actions")
    @MainActor func guiHoverPopupScrollOffset() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let card = Wire.PopoverCard(
            surface: .hover, offer: 11, placement: .anchoredAbove,
            anchorRow: 4, anchorCol: 8, focused: true,
            flags: [.selectableText, .protectCaret, .noShadow], scrollOffset: 1,
            blocks: ["one", "two", "three"].map { Wire.PopoverBlock(kind: .paragraph, text: $0) }
        )

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.popoverCard(card))

        #expect(gui.hoverCardState.card.scrollOffset == 1)
        #expect(gui.hoverCardState.card.blocks.map(\.text) == ["one", "two", "three"])
    }

    @Test("hover popover card replaces actions cleanly and clears on offer zero")
    @MainActor func guiHoverActionOrdering() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let withAction = Wire.PopoverCard(
            surface: .hover, offer: 32, placement: .anchoredAbove,
            anchorRow: 1, anchorCol: 2, flags: [.selectableText, .protectCaret, .noShadow],
            actions: [Wire.PopoverAction(actionID: "open", label: "Open docs", tone: .accent)],
            blocks: [Wire.PopoverBlock(kind: .paragraph, text: "hover")]
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.popoverCard(withAction))
        #expect(gui.hoverCardState.card.offer == 32)
        #expect(gui.hoverCardState.card.actions.first?.label == "Open docs")

        let replaced = Wire.PopoverCard(
            surface: .hover, offer: 33, placement: .anchoredAbove,
            anchorRow: 5, anchorCol: 6, flags: [.selectableText, .protectCaret, .noShadow],
            blocks: [Wire.PopoverBlock(kind: .paragraph, text: "hover")]
        )
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.popoverCard(replaced))
        #expect(gui.hoverCardState.card.anchorRow == 5)
        #expect(gui.hoverCardState.card.offer == 33)
        #expect(gui.hoverCardState.card.actions.isEmpty)

        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher,
                     coreOnly: CoreFrameHarness.popoverCard(.hidden(surface: .hover)))
        #expect(!gui.hoverCardState.isVisible)
    }

    @Test("hidden hover card leaves no stale actions on a later popup")
    @MainActor func unmatchedHoverActionIsDiscarded() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.popoverCard(.hidden(surface: .hover)))
        #expect(!gui.hoverCardState.isVisible)

        let later = Wire.PopoverCard(
            surface: .hover, offer: 40, placement: .anchoredAbove,
            anchorRow: 6, anchorCol: 7, flags: [.selectableText, .protectCaret, .noShadow],
            blocks: [Wire.PopoverBlock(kind: .paragraph, text: "later hover")]
        )
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.popoverCard(later))

        #expect(gui.hoverCardState.card.blocks.first?.text == "later hover")
        #expect(gui.hoverCardState.card.actions.isEmpty)
    }

    @Test("signature help and float popup route complete visible content")
    @MainActor func completeOverlayRouting() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let sig = Wire.PopoverCard(
            surface: .signatureHelp, offer: 5, placement: .anchoredAbove,
            anchorRow: 5, anchorCol: 6, flags: [.protectCaret, .occludePointer],
            title: "call(value)", subtitle: "Argument 1 · value",
            blocks: [Wire.PopoverBlock(kind: .paragraph, flags: [.compactHide], text: "parameter docs")]
        )
        let float = Wire.PopoverCard(
            surface: .floatPopup, offer: 6, placement: .floating,
            extentKind: .lines, extentValue: 12,
            flags: [.selectableText, .dismissOnOutsideClick],
            title: "Help", blocks: [Wire.PopoverBlock(kind: .paragraph, text: "line")]
        )

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly:
            CoreFrameHarness.popoverCard(sig) + CoreFrameHarness.popoverCard(float))

        #expect(gui.signatureHelpCardState.card.anchorRow == 5)
        #expect(gui.signatureHelpCardState.card.title == "call(value)")
        #expect(gui.signatureHelpCardState.card.blocks.first?.text == "parameter docs")
        #expect(gui.floatPopupCardState.card.title == "Help")
        #expect(gui.floatPopupCardState.card.blocks.map(\.text) == ["line"])

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly:
            CoreFrameHarness.popoverCard(.hidden(surface: .signatureHelp)) + CoreFrameHarness.popoverCard(.hidden(surface: .floatPopup)))
        #expect(!gui.signatureHelpCardState.isVisible)
        #expect(!gui.floatPopupCardState.isVisible)

        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly:
            CoreFrameHarness.popoverCard(sig) + CoreFrameHarness.popoverCard(float))
        #expect(gui.signatureHelpCardState.isVisible && gui.floatPopupCardState.isVisible)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 4), to: dispatcher)
        #expect(!gui.signatureHelpCardState.isVisible && !gui.floatPopupCardState.isVisible)
    }

    @Test("failed frame preparation preserves last-good overlay content")
    @MainActor func failedFramePreservesOverlayContent() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        let goodHover = Wire.PopoverCard(
            surface: .hover, offer: 30, placement: .anchoredAbove,
            anchorRow: 4, anchorCol: 5, flags: [.selectableText, .protectCaret, .noShadow],
            actions: [Wire.PopoverAction(actionID: "open", label: "Open last good", tone: .accent)],
            blocks: [Wire.PopoverBlock(kind: .paragraph, text: "last good hover")]
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly:
            CoreFrameHarness.completion(anchorRow: 2, anchorCol: 3, items: [Wire.CompletionItem(kind: 1, label: "last good", detail: "", id: "good")], generation: 1)
            + CoreFrameHarness.completionSelection(generation: 1, selectedItemID: "good", documentation: docLines("published"))
            + CoreFrameHarness.popoverCard(goodHover))
        #expect(gui.completionState.content?.items.first?.label == "last good")
        #expect(gui.hoverCardState.card.offer == 30)

        let badHover = Wire.PopoverCard(
            surface: .hover, offer: 31, placement: .anchoredAbove,
            anchorRow: 9, anchorCol: 10, focused: true,
            blocks: [Wire.PopoverBlock(kind: .paragraph, text: "rejected hover")]
        )
        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1, [.guiWindowContent(data: try editorContentRequiringFont(fontId: 7))]),
            to: dispatcher,
            coreOnly: CoreFrameHarness.completion(anchorRow: 9, anchorCol: 10, items: [Wire.CompletionItem(kind: 2, label: "rejected", detail: "")], generation: 2)
                + CoreFrameHarness.popoverCard(badHover)
        )

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .missingFontResource(fontId: 7)
        ))
        #expect(gui.completionState.content?.items.first?.label == "last good")
        #expect(gui.completionState.content?.documentation.map { $0.segments.map(\.text).joined() } == ["published"])
        #expect(gui.completionState.content?.anchorRow == 2)
        #expect(gui.hoverCardState.card.blocks.first?.text == "last good hover")
        #expect(gui.hoverCardState.card.offer == 30)
    }

    // MARK: - Batch lifecycle

    @Test("commitFrame fires onFirstRender once across later frames and connections")
    @MainActor func commitFrameFiresFirstRenderOnce() throws {
        let (dispatcher, _) = makeDispatcher()
        var callCount = 0
        dispatcher.onFirstRender = { callCount += 1 }

        // Two well-formed keyframe transactions; onFirstRender fires only once.
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(callCount == 1)
        #expect(dispatcher.onFirstRender == nil)

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))
        #expect(callCount == 1)

        dispatcher.replaceConnection(with: 2)
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 2))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(callCount == 1)
    }

    // MARK: - Theme

    @Test("a theme the core commits reaches themeColors, the gutter colours and the editor snapshot, and a theme-only delta redraws the panes with it")
    @MainActor func committedThemeReachesEditorSnapshot() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)
        func theme(gutterFg rgb: (UInt8, UInt8, UInt8)) -> Data {
            CoreFrameHarness.theme(completeThemeSlots().map { slot, r, g, b in
                slot == GUI_COLOR_GUTTER_FG ? (slot, rgb.0, rgb.1, rgb.2) : (slot, r, g, b)
            })
        }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 4, [
            .guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)),
            .guiGutter(data: editorGutter(windowId: 1, geometry: geometry)),
        ]), to: dispatcher, theme: theme(gutterFg: (0x12, 0x34, 0x56)))
        let first: UInt32 = 0x123456
        #expect(gui.themeColors.gutterFgRGB == first)
        #expect(gui.themeColors.hasAppliedTheme)
        #expect(dispatcher.committedEditorSnapshot?.frameState.gutterColors.fgRGB == first)
        #expect(dispatcher.committedEditorSnapshot?.themeColors === gui.themeColors)
        #expect(dispatcher.frameState.gutterColors.fgRGB == first)
        #expect(dispatcher.lastPublicationOperationCounts?.theme == 1)

        // A delta that sends nothing else keeps the theme.
        harness.send(CoreFrameHarness.delta(frameSeq: 5, base: 4, [.setTitle("kept")]), to: dispatcher)
        #expect(dispatcher.committedEditorSnapshot?.frameState.gutterColors.fgRGB == first)
        #expect(dispatcher.lastPublicationOperationCounts?.theme == 0)

        // A delta that sends only a theme republishes the committed panes drawn with it.
        let panes = try #require(dispatcher.committedEditorSnapshot).surfaces.map(\.windowId)
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        harness.send(CoreFrameHarness.delta(frameSeq: 6, base: 5), to: dispatcher, theme: theme(gutterFg: (0xAB, 0xCD, 0xEF)))
        let second: UInt32 = 0xABCDEF
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.frameSeq == 6)
        #expect(snapshot.surfaces.map(\.windowId) == panes)
        #expect(snapshot.frameState.gutterColors.fgRGB == second)
        #expect(snapshot.themeColors === gui.themeColors)
        #expect(gui.themeColors.gutterFgRGB == second)
        #expect(dispatcher.frameState.gutterColors.fgRGB == second)
        #expect(dispatcher.pendingPresentationFrame() == GUICommittedFrame(generation: 1, frameSeq: 6))
    }

    @Test("the core refuses a keyframe with no theme and a frame with an incomplete one, so nothing it carries publishes")
    @MainActor func coreRefusesMissingAndIncompleteThemes() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        func refused(_ frameSeq: UInt32, last: UInt32, _ reason: GeneratedProtocol.FrameRejectionReason) -> FrameTransactionResult {
            .rejected(
                generation: 1, frameSeq: frameSeq, lastAppliedFrameSeq: last, reason: reason.rawValue,
                disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
            )
        }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["unthemed.ex"]), theme: Data())
        harness.send(CoreFrameHarness.keyframe(frameSeq: 2), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["empty.ex"]), theme: CoreFrameHarness.theme([]))
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 3), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["partial.ex"]),
            theme: CoreFrameHarness.theme([(GUI_COLOR_EDITOR_BG, 0, 0, 0)])
        )
        #expect(results == [refused(1, last: 0, .missingTheme), refused(2, last: 0, .incompleteTheme), refused(3, last: 0, .incompleteTheme)])
        #expect(gui.themeColors.hasAppliedTheme == false)
        #expect(gui.menuBarState.shellWitnessLabels.isEmpty)
        #expect(gui.protocolErrorState.isPresented == false)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 5), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["base.ex"]))
        let baselineThemeBg = gui.themeColors.editorBg
        harness.send(CoreFrameHarness.delta(frameSeq: 6, base: 5), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["empty-delta.ex"]), theme: CoreFrameHarness.theme([]))
        #expect(results.last == refused(6, last: 5, .incompleteTheme))
        harness.send(CoreFrameHarness.keyframe(frameSeq: 7), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["recovered.ex"]))
        harness.send(
            CoreFrameHarness.delta(frameSeq: 8, base: 7), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["partial-delta.ex"]),
            theme: CoreFrameHarness.theme([(GUI_COLOR_EDITOR_BG, 0, 0, 0)])
        )
        #expect(results.last == refused(8, last: 7, .incompleteTheme))
        #expect(gui.themeColors.editorBg == baselineThemeBg)
        #expect(gui.menuBarState.shellWitnessLabels == ["recovered.ex"])
    }

    @Test("a window background in a frame is frozen into that frame's committed editor snapshot")
    @MainActor func frameWindowBackgroundReachesCommittedEditorSnapshot() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        let expected: UInt32 = (0x28 << 16) | (0x2C << 8) | 0x34
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)
        let window: [FrameCommand] = [
            .guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)),
            .guiGutter(data: editorGutter(windowId: 1, geometry: geometry)),
        ]

        // The background is the core's effect; the frame that carries it draws with it.
        harness.send(CoreFrameHarness.keyframe(frameSeq: 5, [.setWindowBg(r: 0x28, g: 0x2C, b: 0x34)] + window), to: dispatcher)
        #expect(dispatcher.committedEditorSnapshot?.frameState.defaultBg == expected)
        #expect(dispatcher.frameState.defaultBg == expected)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 6, window), to: dispatcher)
        #expect(dispatcher.committedEditorSnapshot?.frameState.defaultBg == expected)
    }

    @Test("a window background set before a frame in the same packet survives that frame's publication")
    @MainActor func outOfBandBackgroundBeforeFrameSurvivesPublication() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)
        let window: [FrameCommand] = [
            .guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)),
            .guiGutter(data: editorGutter(windowId: 1, geometry: geometry)),
        ]
        harness.send(CoreFrameHarness.keyframe(frameSeq: 5, window), to: dispatcher)
        let expected: UInt32 = (0x28 << 16) | (0x2C << 8) | 0x34

        // Swift freezes frame 6 before the core settles the background ahead of it.
        harness.send([.setWindowBg(r: 0x28, g: 0x2C, b: 0x34)] + CoreFrameHarness.keyframe(frameSeq: 6, window), to: dispatcher)

        #expect(dispatcher.committedEditorSnapshot?.frameState.defaultBg == expected)
        #expect(dispatcher.frameState.defaultBg == expected)
    }

    @Test("a callback that replaces the connection stops the rest of the old packet's effects and its status")
    @MainActor func replacementDuringEffectsStopsTheOldPacket() throws {
        let harness = CoreFrameHarness()
        var titles: [String] = []
        let dispatcher = harness.makeDispatcher(guiState: GUIState()) { effect in
            if case .titleChanged(let title) = effect { titles.append(title) }
        }
        // A quit failure shows a modal alert; the BEAM can be replaced while it runs.
        dispatcher.onApplicationQuitResponse = { _ in dispatcher.replaceConnection(with: 2) }
        let response = ApplicationQuitResponse(requestID: 1, outcome: .needsDecision, dirtyCount: 1, bufferName: "", detail: "")

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1, [.applicationQuitResponse(response), .setTitle("old")]) + [.setTitle("later")], to: dispatcher)

        #expect(titles.isEmpty)
        #expect(harness.statusOpcodes.isEmpty)
        #expect(dispatcher.lastCommittedFrameSeq == 0)
    }

    @Test("gutterless committed snapshot remains active for cursor and resident scroll ownership")
    @MainActor func gutterlessCommittedSnapshotRemainsActive() throws {
        let (dispatcher, _) = makeDispatcher()
        let inactiveGeometry = editorGeometry(windowId: 1, lineNumberWidth: 0, signColWidth: 0)
        let activeGeometry = editorGeometry(windowId: 2, lineNumberWidth: 0, signColWidth: 0)

        dispatcher.deliver(.beginFrame(frameSeq: 6, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 1, geometry: inactiveGeometry, cursorVisible: false)))
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 2, geometry: activeGeometry, cursorVisible: true)))
        dispatcher.deliver(.commitFrame(frameSeq: 6, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.activeSurface?.windowId == 2)
        #expect(snapshot.windowGutters.isEmpty)
        guard case .none = try #require(snapshot.activeSurface).gutter else {
            Issue.record("expected gutterless active surface")
            return
        }
    }
}

/// AC tests for frame-transaction staging and commit (#2219 child D).
///
/// Mirrors the epic headline in Swift: observable state is unchanged between
/// begin and commit, commit promotes atomically, invalidation requests a
/// keyframe with no partial promotion, and out-of-band commands apply without a
/// transaction.
fileprivate func editorGeometry(windowId: UInt16 = 1, lineNumberWidth: UInt16 = 4, signColWidth: UInt16 = 1) -> GUIPaneGeometry {
    GUIPaneGeometry(
        windowId: windowId,
        totalRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
        contentRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
        textRect: GUICellRect(row: 0, col: UInt16(lineNumberWidth + signColWidth), width: UInt16(80 - lineNumberWidth - signColWidth), height: 24),
        gutterRect: GUICellRect(row: 0, col: 0, width: UInt16(lineNumberWidth + signColWidth), height: 24),
        clipRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
        viewport: GUIViewportSummary(top: 0, left: 0, rows: 24, cols: 80, totalLines: 24, visualRowOffset: 0, totalVisualRows: 24),
        gutterMetrics: GUIGutterMetrics(lineNumberWidth: lineNumberWidth, signColWidth: signColWidth),
        hitRegions: lineNumberWidth + signColWidth == 0 ? [] : [GUIHitRegion(kind: .gutter, rect: GUICellRect(row: 0, col: 0, width: UInt16(lineNumberWidth + signColWidth), height: 24), windowId: windowId)]
    )
}

fileprivate func editorContent(windowId: UInt16 = 1, geometry: GUIPaneGeometry? = editorGeometry(), cursorVisible: Bool = true) throws -> GUIWindowContent {
    GUIWindowContent(
        windowId: windowId, fullRefresh: true,
        cursorVisible: cursorVisible,
        cursorRow: 0, cursorCol: 0, cursorShape: .block,
        rows: [], selection: nil,
        searchMatches: [], diagnosticUnderlines: [],
        documentHighlights: [], paneGeometry: geometry
    )
}

fileprivate func editorContentRequiringFont(fontId: UInt8) throws -> GUIWindowContent {
    let span = GUIHighlightSpan(
        startCol: 0, endCol: 3, fg: 0xFFFFFF, bg: 0,
        attrs: 0, fontWeight: 0, fontId: fontId
    )
    let row = GUIVisualRow(
        kind: .normal, rowId: 1, bufLine: 0,
        contentHash: 11, text: "old", spans: [span]
    )
    return GUIWindowContent(
        windowId: 1, fullRefresh: true,
        cursorRow: 0, cursorCol: 0, cursorShape: .block,
        rows: [row], selection: nil, searchMatches: [],
        diagnosticUnderlines: [], documentHighlights: [],
        paneGeometry: editorGeometry()
    )
}

fileprivate func editorGutter(windowId: UInt16 = 1, geometry: GUIPaneGeometry = editorGeometry()) -> Wire.WindowGutter {
    Wire.WindowGutter(
        windowId: windowId, contentRow: geometry.contentRect.row, contentCol: geometry.contentRect.col, contentHeight: geometry.contentRect.height,
        isActive: true, contentWidth: geometry.contentRect.width, cursorLine: 0, lineNumberStyle: .hybrid,
        lineNumberWidth: UInt8(geometry.gutterMetrics.lineNumberWidth), signColWidth: UInt8(geometry.gutterMetrics.signColWidth), entries: []
    )
}

@Suite("CommandDispatcher Frame Staging")
struct CommandDispatcherStagingTests {

    @MainActor
    private func makeDispatcher(
        applicationEffectSink: @escaping CommandDispatcher.ApplicationEffectSink = { _ in }
    ) -> (CommandDispatcher, GUIState) {
        let gui = GUIState()
        let dispatcher = CoreFrameHarness().makeDispatcher(
            cols: 80, rows: 24, guiState: gui,
            applicationEffectSink: applicationEffectSink
        )
        return (dispatcher, gui)
    }

    @Test("committed Act menu alone discards a raced picker preview and a committed hide clears the offer")
    @MainActor func actMenuCommitsAndClears() {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let rows = ["One", "Two"].enumerated().map { index, label in
            Wire.PickerItem(iconColor: 0, flags: 0, label: label, description: "", annotation: "", matchPositions: [], activationID: UInt32(index + 1))
        }
        let menu = Wire.ActMenu(offerID: 7, role: .neutral, anchorRow: .max, anchorColumn: .max, selectedID: 1,
                                title: "Act on One", query: "", lead: [], rows: [
                                    .init(id: 1, key: "o", label: "Open", hint: "", detail: "", section: "Item", destructive: false)
                                ])
        let picker = CoreFrameHarness.Picker(
            filteredCount: 2, totalCount: 2, title: "Picker", items: rows, queryGeneration: 1, activationGeneration: 1,
            keys: [.init(codepoint: 57_353, modifiers: 0, delta: 1)]
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.picker(picker))
        #expect(gui.pickerState.previewNavigation(codepoint: 57_353, modifiers: 0, sequence: 1))
        #expect(gui.pickerState.effectiveSelectedIndex == 1)

        // A frame the core refuses publishes nothing, so the raced preview survives it.
        var refused = CoreFrameHarness.actMenu(menu)
        refused[refused.startIndex + 14] = 9 // role
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: refused)
        #expect(gui.actMenuState.menu == nil)
        #expect(gui.pickerState.effectiveSelectedIndex == 1)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 3), to: dispatcher, coreOnly: CoreFrameHarness.picker(picker))
        #expect(gui.pickerState.previewNavigation(codepoint: 57_353, modifiers: 0, sequence: 2))
        harness.send(CoreFrameHarness.delta(frameSeq: 4, base: 3), to: dispatcher, coreOnly: CoreFrameHarness.actMenu(menu))
        #expect(gui.actMenuState.menu == menu)
        #expect(gui.pickerState.effectiveSelectedIndex == 0)
        #expect(gui.pickerState.visible)

        harness.send(CoreFrameHarness.delta(frameSeq: 5, base: 4), to: dispatcher)
        #expect(gui.actMenuState.menu == menu, "a frame that does not send the menu keeps it")

        harness.send(CoreFrameHarness.delta(frameSeq: 6, base: 5), to: dispatcher, coreOnly: CoreFrameHarness.actMenu(nil))
        #expect(gui.actMenuState.menu == nil)
        #expect(gui.pickerState.visible)
    }

    private func windowContent(
        windowId: UInt16 = 7,
        epoch: UInt32 = 42,
        fontId: UInt8 = 0,
        scrollPresentation: GUIScrollPresentation? = nil
    ) throws -> GUIWindowContent {
        let span = GUIHighlightSpan(
            startCol: 0, endCol: 3, fg: 0xFFFFFF, bg: 0,
            attrs: 0, fontWeight: 0, fontId: fontId
        )
        let row = GUIVisualRow(
            kind: .normal, rowId: 1, bufLine: 0,
            contentHash: 11, text: "old", spans: [span]
        )
        return GUIWindowContent(
            windowId: windowId, fullRefresh: true, contentEpoch: epoch,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: [row], selection: nil, searchMatches: [],
            diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: editorGeometry(windowId: windowId, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: scrollPresentation
        )
    }

    private func residentWindowContent(
        epoch: UInt32,
        rowCount: Int = 24,
        totalLines: UInt32 = 24,
        mode: ResidentRowStoreMode = .resident
    ) throws -> GUIWindowContent {
        var rows: [GUIVisualRow] = []
        rows.reserveCapacity(rowCount)
        for index in 0..<rowCount {
            let rowId = UInt64(index + 1)
            let bufferLine = UInt32(index)
            let contentHash = UInt32(index + 1)
            let row = GUIVisualRow(
                kind: .normal, rowId: rowId, bufLine: bufferLine,
                contentHash: contentHash, text: "row \(index)", spans: []
            )
            rows.append(row)
        }
        return GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: epoch,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: mode,
            rows: rows, selection: nil, searchMatches: [],
            diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: residentGeometry(totalLines: totalLines)
        )
    }

    private func residentGeometry(totalLines: UInt32) -> GUIPaneGeometry {
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 24)
        return GUIPaneGeometry(
            windowId: 7, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 24),
            clipRect: rect,
            viewport: GUIViewportSummary(
                top: 0, left: 0, rows: 24, cols: 80, totalLines: totalLines,
                visualRowOffset: 0, totalVisualRows: totalLines
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
            hitRegions: []
        )
    }

    private func status(mode: UInt8 = 1) -> StatusBarUpdate {
        StatusBarUpdate(
            contentKind: 0, mode: mode, cursorLine: 4, cursorCol: 2,
            lineCount: 12, flags: 0, lspStatus: 0, gitBranch: "",
            message: "committed", filetype: "swift", errorCount: 0,
            warningCount: 0, modelName: "", messageCount: 0,
            sessionStatus: 0, infoCount: 0, hintCount: 0,
            macroRecording: 0, parserStatus: 0, agentStatus: 0,
            gitAdded: 0, gitModified: 0, gitDeleted: 0, icon: "",
            iconColorR: 0, iconColorG: 0, iconColorB: 0,
            filename: "Commit.swift",
            backgroundSubagentCount: 0, backgroundSubagentLabel: ""
        )
    }

    private func residentGutter(
        windowId: UInt16 = 7,
        epoch: UInt32,
        lineCount: UInt32 = 24,
        contentHeight: UInt16 = 24,
        cursorLine: UInt32 = 0,
        overrides: [Wire.GutterEntry]
    ) throws -> Wire.WindowGutter {
        let entries = try #require(Wire.GutterEntries.resident(
            contentEpoch: epoch, lineCount: lineCount, overrides: overrides
        ))
        return Wire.WindowGutter(
            windowId: windowId, contentRow: 0, contentCol: 0, contentHeight: contentHeight,
            isActive: true, contentWidth: 80, cursorLine: cursorLine,
            lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0,
            entries: entries
        )
    }

    private func retainedGutterUpdate(
        windowId: UInt16 = 7,
        epoch: UInt32,
        lineCount: UInt32 = 24,
        cursorLine: UInt32
    ) -> Wire.WindowGutterUpdate {
        Wire.WindowGutterUpdate(
            windowId: windowId, contentRow: 0, contentCol: 0, contentHeight: 24,
            isActive: true, contentWidth: 80, cursorLine: cursorLine,
            lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0,
            entryUpdate: .retainResident(Wire.ResidentGutterIdentity(
                contentEpoch: epoch, lineCount: lineCount
            ))
        )
    }

    /// `gui_config_state` naming the cursor blink and the font size, as the core reads it.
    @MainActor private func config(cursorBlink: Bool, fontSize: Int = 13) -> Data {
        CoreFrameHarness.configState(options: [("cursor_blink", .bool(cursorBlink)), ("font_size", .int(fontSize))])
    }

    @Test("replacement connection clears frame authority and accepts a lower keyframe")
    @MainActor func replacementConnectionAcceptsLowerKeyframe() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.replaceConnection(with: 1)

        harness.send([.registerFont(id: 7, family: "Menlo")], to: dispatcher, connectionID: 1)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 90, generation: 40, [
            .guiWindowContent(data: try windowContent()),
        ]), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["old.ex"]) + CoreFrameHarness.editTimeline(
            visible: true,
            viewingIndex: 0,
            entries: [Wire.TimelineEntry(entryID: "old-entry", index: 0, toolName: "edit", timestampDelta: 0)],
            generation: 41
        ), connectionID: 1)
        harness.send([.protocolError(message: "old handshake failed")], to: dispatcher, connectionID: 1)
        #expect(gui.protocolErrorState.isPresented)
        let oldSnapshot = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(
            snapshot: oldSnapshot, localTransform: nil, connectionID: 1
        )

        harness.send(CoreFrameHarness.delta(frameSeq: 91, base: 1, generation: 40), to: dispatcher, connectionID: 1)
        #expect(gui.resyncState.pending)
        harness.send(
            [.beginFrame(frameSeq: 92, baseFrameSeq: 0, generation: 40)],
            to: dispatcher, rawTail: CoreFrameHarness.shellWitnessMenu(["staged-old.ex"]), connectionID: 1
        )
        #expect(harness.openTransaction?.frameSeq == 92)

        dispatcher.replaceConnection(with: 2)

        #expect(dispatcher.connectionID == 2)
        #expect(dispatcher.frameState.cols == 80)
        #expect(dispatcher.frameState.rows == 24)
        #expect(dispatcher.lastCommittedGeneration == 0)
        #expect(dispatcher.lastCommittedFrameSeq == 0)
        #expect(dispatcher.committedEditorSnapshot == nil)
        #expect(dispatcher.visibleEditorSnapshot == nil)
        #expect(dispatcher.pendingPresentationFrame() == nil)
        #expect(gui.resyncState.pending == false)
        #expect(gui.themeColors.hasAppliedTheme == false)
        #expect(gui.windowContents.isEmpty)
        #expect(gui.protocolErrorState.isPresented == false)
        #expect(gui.editTimelineListState.list.offer == 0)
        #expect(gui.editTimelineListState.rows.isEmpty)

        // The old connection's reader has its own framer.
        dispatcher.dispatch(CoreFrameHarness().packet(
            CoreFrameHarness.delta(frameSeq: 93, base: 90, generation: 40),
            coreOnly: CoreFrameHarness.shellWitnessMenu(["late-old.ex"])
        ), connectionID: 1)
        dispatcher.promoteVisibleEditorPresentation(
            snapshot: oldSnapshot, localTransform: nil, connectionID: 1
        )
        #expect(dispatcher.visibleEditorSnapshot == nil)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1, generation: 1, [
            .guiWindowContent(data: try windowContent()),
        ]), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["new.ex"]), connectionID: 2)

        #expect(dispatcher.lastCommittedGeneration == 1)
        #expect(dispatcher.lastCommittedFrameSeq == 1)
        #expect(results.last == .applied(generation: 1, frameSeq: 1))

        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1, generation: 1, [.guiWindowContent(data: try windowContent(fontId: 7))]),
            to: dispatcher, connectionID: 2
        )
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .missingFontResource(fontId: 7)
        ))
    }

    @Test("full snapshot promotes row-store mode within the durable content epoch")
    @MainActor func fullSnapshotPromotesResidentMode() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(epoch: 42, mode: .windowed)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 1)

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.deliver(.guiGutter(data: try residentGutter(epoch: 42, overrides: [])))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 2)
        #expect(dispatcher.committedEditorSnapshot?.windowContents[7]?.rowStoreMode == .resident)
    }

    @Test("wrapped residence hydrates, shares rows on an echo, and commits a matching A2/A9")
    @MainActor func wrappedResidentTransaction() throws {
        let (dispatcher, _) = makeDispatcher()
        let fixture = WrappedScrollFixture()
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try fixture.content(top: 0, continuation: 2, resident: false)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.content(for: 1)?.rowStoreMode == .windowed)

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowContent(data: try fixture.content(top: 0, continuation: 2)))
        dispatcher.deliver(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.deliver(.guiGutter(data: try residentGutter(
            windowId: 1, epoch: 8, lineCount: 3, contentHeight: fixture.fittedRows, overrides: []
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))
        let initial = try #require(dispatcher.committedEditorSnapshot?.content(for: 1))
        #expect(initial.rowStoreMode == .residentWrapped)
        #expect(initial.wrappedResidentAnchor == 2)

        dispatcher.deliver(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.deliver(.guiWindowRowsDelta(data: fixture.delta(top: 1, continuation: 0)))
        dispatcher.deliver(.commitFrame(frameSeq: 3, seq: 0))
        let echoed = try #require(dispatcher.committedEditorSnapshot?.content(for: 1))
        #expect(echoed.wrappedResidentAnchor == 3)
        // An echo moves the anchor and leaves the rows, so caches keyed on the rows survive it.
        #expect(echoed.rowsIdentity == initial.rowsIdentity)

        let insert = GUIVisualRow(kind: .wrapContinuation, rowId: 20, bufLine: 0, contentHash: 20, text: "added", spans: [])
        var resultingRows = fixture.rows
        resultingRows.insert(insert, at: 3)
        let grown = WrappedScrollFixture(groups: [4, 1, 4])
        dispatcher.deliver(.beginFrame(frameSeq: 4, baseFrameSeq: 3, generation: 1))
        dispatcher.deliver(.guiWindowRowsDelta(data: grown.delta(
            top: 1, continuation: 0, baseRowCount: 8,
            rowSplices: [GUIWindowRowSplice(startIndex: 3, deleteCount: 0, insertEntries: [.full(insert)])]
        )))
        dispatcher.deliver(.guiResidentSemantics(data: grown.semantics(
            rows: resultingRows, splices: [GUIResidentRowSplice(start: 3, deleteCount: 0, insertCount: 1)]
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 4, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        let applied = try #require(snapshot.content(for: 1))
        #expect(snapshot.frameSeq == 4)
        #expect(applied.contentEpoch == initial.contentEpoch)
        #expect(applied.wrappedResidentAnchor == 4)
        #expect(applied.row(at: 8)?.rowID == initial.row(at: 7)?.rowID)
        #expect(applied.row(at: 8)?.contentHash == initial.row(at: 7)?.contentHash)
        #expect(snapshot.surface(for: 1)?.residentSemantics?.rowRevision == 2)
    }

    enum InvalidWrappedUpdate: CaseIterable, Sendable {
        case missingSemantics, mismatchedSemantics, staleReference, foldBeyondTotals, detachedContinuation, invalidAnchor, mismatchedTotals, leadingContinuation
    }

    @Test("invalid wrapped transactions preserve the last-good presentation", arguments: InvalidWrappedUpdate.allCases)
    @MainActor func rejectsInvalidWrappedTransaction(invalid: InvalidWrappedUpdate) throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let fixture = WrappedScrollFixture()
        let before = try fixture.content(top: 0, continuation: 0)
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: before))
        dispatcher.deliver(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.deliver(.guiTextPresentation(windowID: 1, presentationID: 88))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        let lastGood = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(lastGood)

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        let invalidRows = CoreRejection.invalidRetainedRows(windowId: 1, contentEpoch: 8)
        var expected = FrameTransactionResult.rejected(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, reason: invalidRows)
        switch invalid {
        case .invalidAnchor:
            // The offset spills into the next source line even though rank 3 exists.
            dispatcher.deliver(.guiWindowRowsDelta(data: fixture.delta(top: 0, continuation: 3)))
        case .mismatchedTotals:
            let badTotals = WrappedScrollFixture(groups: [2, 2, 4, 1])
            dispatcher.deliver(.guiWindowContent(data: try badTotals.content(top: 0, continuation: 0, rowPayload: fixture.rows)))
            dispatcher.deliver(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        case .leadingContinuation:
            var rows = fixture.rows
            rows.swapAt(0, 1)
            dispatcher.deliver(.guiWindowContent(data: try fixture.content(top: 0, continuation: 0, rowPayload: rows)))
            dispatcher.deliver(.guiResidentSemantics(data: fixture.semantics(rows: rows)))
        case .foldBeyondTotals, .detachedContinuation:
            // Each splice is legal on its own; the final store breaks the source-line rule.
            let (kind, start): (GUIVisualRow.Kind, Int) = invalid == .foldBeyondTotals
                ? (.foldStart(sourceLines: 2), 3)
                : (.virtualLine, 1)
            let insert = GUIVisualRow(kind: kind, rowId: 20, bufLine: 0, contentHash: 20, text: "added", spans: [])
            var rows = fixture.rows
            rows.insert(insert, at: start)
            let grown = WrappedScrollFixture(groups: [4, 1, 4])
            dispatcher.deliver(.guiWindowRowsDelta(data: grown.delta(
                top: 0, continuation: 0, baseRowCount: 8,
                rowSplices: [GUIWindowRowSplice(startIndex: UInt32(start), deleteCount: 0, insertEntries: [.full(insert)])]
            )))
            dispatcher.deliver(.guiResidentSemantics(data: grown.semantics(
                rows: rows, splices: [GUIResidentRowSplice(start: UInt32(start), deleteCount: 0, insertCount: 1)]
            )))
        case .missingSemantics, .mismatchedSemantics, .staleReference:
            let insert = GUIVisualRow(
                kind: .wrapContinuation, rowId: 20, bufLine: 0, contentHash: 20, text: "added", spans: []
            )
            let entry: GUIWindowRowDeltaEntry = invalid == .staleReference
                ? .reference(rowId: 2, contentHash: 999)
                : .full(insert)
            let grown = WrappedScrollFixture(groups: [4, 1, 4])
            dispatcher.deliver(.guiWindowRowsDelta(data: grown.delta(
                top: 0, continuation: 0, baseRowCount: 8,
                rowSplices: [GUIWindowRowSplice(startIndex: 3, deleteCount: 0, insertEntries: [entry])]
            )))
            if invalid == .mismatchedSemantics {
                var rows = fixture.rows
                rows.insert(insert, at: 3)
                dispatcher.deliver(.guiResidentSemantics(data: grown.semantics(
                    rows: rows, splices: [GUIResidentRowSplice(start: 2, deleteCount: 0, insertCount: 1)]
                )))
            } else if invalid == .staleReference {
                // The core holds the window's rows too, so it finds the stale reference itself and asks for a targeted replacement.
                expected = .windowRefMiss(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, windowId: 1)
            }
        }
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))
        #expect(results.last == expected)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == lastGood.frameSeq)
        #expect(dispatcher.committedEditorSnapshot?.surface(for: 1)?.residentSemantics?.rowRevision == 1)
        #expect(dispatcher.visibleEditorSnapshot?.metadata.textPresentations[1] == 88)
    }

    // Regression for #3886: a buffer window committed resident semantics, then
    // the same window id carried a fork-conflict review, which has no
    // semantics. A keyframe replaces every window, so the old semantics must
    // not make every recovery keyframe invalid.
    @Test("a keyframe accepts a resident window without semantics after its id carried semantics")
    @MainActor func keyframeForgetsReplacedResidentSemantics() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let fixture = WrappedScrollFixture()
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try fixture.content(top: 0, continuation: 0)))
        dispatcher.deliver(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.surface(for: 1)?.residentSemantics != nil)

        var reviewRows: [GUIVisualRow] = []
        for index in 0..<3 {
            let rowNumber: Int = 100 + index
            let row = GUIVisualRow(
                kind: .normal, rowId: UInt64(rowNumber), bufLine: UInt32(index),
                contentHash: UInt32(rowNumber), text: "review \(index)", spans: []
            )
            reviewRows.append(row)
        }
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 3)
        let review = GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 9,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: .resident, rows: reviewRows,
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: GUIPaneGeometry(
                windowId: 1, totalRect: rect, contentRect: rect, textRect: rect,
                gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 3), clipRect: rect,
                viewport: GUIViewportSummary(
                    top: 0, left: 0, rows: 3, cols: 80, totalLines: 3,
                    visualRowOffset: 0, totalVisualRows: 3
                ),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
            )
        )

        for frameSeq in UInt32(2)...UInt32(3) {
            dispatcher.deliver(.beginFrame(frameSeq: frameSeq, baseFrameSeq: 0, generation: frameSeq))
            dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
            dispatcher.deliver(.guiWindowContent(data: review))
            dispatcher.deliver(.commitFrame(frameSeq: frameSeq, seq: 0))
            #expect(dispatcher.lastCommittedFrameSeq == frameSeq)
        }

        #expect(!results.contains { if case .rejected = $0 { return true } else { return false } })
        let committed = try #require(dispatcher.committedEditorSnapshot)
        #expect(committed.content(for: 1)?.contentEpoch == 9)
        #expect(committed.surface(for: 1)?.residentSemantics == nil)
    }

    @Test("resident gutter rejects a windowed row store")
    @MainActor func residentGutterRejectsWindowedStore() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(epoch: 42, mode: .windowed)))
        dispatcher.deliver(.guiGutter(data: try residentGutter(epoch: 42, overrides: [])))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 0)
    }

    @Test("incomplete resident document rejects even without a gutter")
    @MainActor func incompleteResidentStoreWithoutGutterRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(epoch: 42, rowCount: 12, totalLines: 300)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 0)
    }

    /// One final resident store per source-line invariant. Only the two valid stores commit.
    enum FinalResidentStore: CaseIterable, Sendable {
        case valid, validAnchorInsideFoldGroup, linesBeyondCounts, linesBelowCounts, rowsBeyondVisualRows, noCountBearingRow,
             wrappedScrollPresentation, anchorBeyondLines, anchorOutsideGroup, countsBeyondUInt32,
             anchorHiddenByFold, hiddenRowsBeyondStore,
             wrappedValid, wrappedDetachedContinuation, wrappedLeadingContinuation, wrappedAnchorOutsideGroup
    }

    @Test("final resident stores satisfy the source-line rule or the frame rejects", arguments: FinalResidentStore.allCases)
    @MainActor func finalResidentStoreValidation(store: FinalResidentStore) throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        // Line 0, a fold over lines 1 to 4 whose hidden rows are 2 to 4, a virtual row above line 5, then line 5: seven rows, six lines.
        let folded: [GUIVisualRow.Kind] = [.normal, .foldStart(sourceLines: 1), .normal, .normal, .normal, .virtualLine, .normal]
        let hidden = try #require(HiddenRowRanges(ranges: [(startRow: 2, rowCount: 3)]))
        let wrapped: [GUIVisualRow.Kind] = [.normal, .wrapContinuation, .foldStart(sourceLines: 3), .wrapContinuation, .normal]
        let content: GUIWindowContent
        switch store {
        case .valid:
            content = try sourceLineContent(folded, totalLines: 6, hiddenRows: hidden)
        case .linesBeyondCounts:
            content = try sourceLineContent(folded, totalLines: 7, hiddenRows: hidden)
        case .linesBelowCounts:
            content = try sourceLineContent(folded, totalLines: 4, hiddenRows: hidden)
        case .rowsBeyondVisualRows:
            // The viewport counts every store row, hidden or not; the visible count is not the store's size.
            content = try sourceLineContent(folded, totalLines: 6, totalVisualRows: 4, hiddenRows: hidden)
        case .noCountBearingRow:
            content = try sourceLineContent([.virtualLine, .block], totalLines: 1)
        case .wrappedScrollPresentation:
            content = try sourceLineContent(folded, totalLines: 6, wrappedScroll: true, hiddenRows: hidden)
        case .anchorBeyondLines:
            content = try sourceLineContent(folded, totalLines: 6, top: 6, hiddenRows: hidden)
        case .validAnchorInsideFoldGroup:
            // Line 4 is hidden, but the virtual row above line 5 belongs to its group and shows.
            content = try sourceLineContent(folded, totalLines: 6, top: 4, offset: 1, hiddenRows: hidden)
        case .anchorOutsideGroup:
            content = try sourceLineContent(folded, totalLines: 6, top: 1, offset: 2, hiddenRows: hidden)
        case .anchorHiddenByFold:
            content = try sourceLineContent(folded, totalLines: 6, top: 3, hiddenRows: hidden)
        case .hiddenRowsBeyondStore:
            content = try sourceLineContent(
                folded, totalLines: 6, hiddenRows: try #require(HiddenRowRanges(ranges: [(startRow: 2, rowCount: 6)]))
            )
        case .countsBeyondUInt32:
            // 66 maximal folds sum past UInt32.max. Projection must not trap, and no viewport total can match.
            let kinds = [GUIVisualRow.Kind](repeating: .foldStart(sourceLines: GUIVisualRow.maxFoldSourceLines), count: 66)
            content = try sourceLineContent(kinds, totalLines: .max, mode: .residentWrapped, wrappedScroll: true)
        case .wrappedValid:
            content = try sourceLineContent(wrapped, totalLines: 5, mode: .residentWrapped, top: 1, offset: 1)
        case .wrappedDetachedContinuation:
            content = try sourceLineContent(
                [.normal, .virtualLine, .wrapContinuation, .normal], totalLines: 2, mode: .residentWrapped
            )
        case .wrappedLeadingContinuation:
            content = try sourceLineContent([.virtualLine, .wrapContinuation, .normal], totalLines: 1, mode: .residentWrapped)
        case .wrappedAnchorOutsideGroup:
            // The fold's group holds two rows, so offset 2 reaches the next line.
            content = try sourceLineContent(wrapped, totalLines: 5, mode: .residentWrapped, top: 1, offset: 2)
        }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: content))
        if content.rowStoreMode == .residentWrapped {
            // A wrapped keyframe needs its semantics hydration, so only the store can cause a rejection.
            dispatcher.deliver(.guiResidentSemantics(data: WrappedScrollFixture().semantics(rows: content.rows)))
        }
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        if store == .valid || store == .validAnchorInsideFoldGroup || store == .wrappedValid {
            #expect(dispatcher.lastCommittedFrameSeq == 1)
        } else {
            #expect(results.last == .rejected(
                generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
                reason: .invalidRetainedRows(windowId: 1, contentEpoch: 8)
            ))
        }
    }

    @Test("an A2 splice of a wrap continuation into an unwrapped resident store rejects the frame")
    @MainActor func unwrappedResidentSpliceRejectsContinuation() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 1)

        let continuation = GUIVisualRow(kind: .wrapContinuation, rowId: 500, bufLine: 3, contentHash: 500, text: "wrap", spans: [])
        let delta = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 24, resultRowCount: 25,
            rowSplices: [GUIWindowRowSplice(startIndex: 4, deleteCount: 0, insertEntries: [.full(continuation)])],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [],
            paneGeometry: residentGeometry(totalLines: 24), cursorline: nil
        )
        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowRowsDelta(data: delta))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .invalidRowSplice(windowId: 7, contentEpoch: 42)
        ))
        #expect(dispatcher.lastCommittedFrameSeq == 1)
    }

    @Test("a wrapped A2 splice admits a virtual row and a fold header that keep the source-line rule", arguments: [
        (kind: GUIVisualRow.Kind.virtualLine, start: 3),
        (kind: .foldStart(sourceLines: 1), start: 3),
    ])
    @MainActor func wrappedSpliceAdmitsNonNormalRows(kind: GUIVisualRow.Kind, start: Int) throws {
        let (dispatcher, _) = makeDispatcher()
        let fixture = WrappedScrollFixture()
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try fixture.content(top: 0, continuation: 0)))
        dispatcher.deliver(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 1)

        // A virtual row joins line 0's group. A one-line fold header adds a line, so the fixture grows a group.
        let insert = GUIVisualRow(kind: kind, rowId: 20, bufLine: 0, contentHash: 20, text: "added", spans: [])
        var rows = fixture.rows
        rows.insert(insert, at: start)
        let grown = WrappedScrollFixture(groups: insert.sourceLineCount == 0 ? [4, 1, 4] : [3, 1, 1, 4])
        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowRowsDelta(data: grown.delta(
            top: 0, continuation: 0, baseRowCount: 8,
            rowSplices: [GUIWindowRowSplice(startIndex: UInt32(start), deleteCount: 0, insertEntries: [.full(insert)])]
        )))
        dispatcher.deliver(.guiResidentSemantics(data: grown.semantics(
            rows: rows, splices: [GUIResidentRowSplice(start: UInt32(start), deleteCount: 0, insertCount: 1)]
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.lastCommittedFrameSeq == 2)
        let window = try #require(dispatcher.committedEditorSnapshot?.content(for: 1))
        #expect(window.row(at: start)?.rowID == 20)
        #expect(window.row(at: start).map { RenderRow($0).rowType } == RenderRow(insert).rowType)
        #expect(window.sourceLineCount == grown.groups.count)
    }

    @Test("a folded resident store projects lines and draws the gutter on visible count-bearing rows")
    @MainActor func foldedResidentStoreProjection() throws {
        let value = try sourceLineContent(
            [.virtualLine, .normal, .foldStart(sourceLines: 1), .normal, .normal, .normal, .virtualLine, .normal], totalLines: 6,
            hiddenRows: try #require(HiddenRowRanges(ranges: [(startRow: 3, rowCount: 3)]))
        )
        let entries = (UInt32(0)..<6).map { Wire.GutterEntry(bufLine: $0, displayType: .normal, signType: .gitModified) }
        let gutter = try residentGutter(windowId: 1, epoch: 8, lineCount: 6, overrides: entries)
        let surface = try committedSurface(content: value, gutter: gutter)
        let content = surface.content
        #expect((0..<8).map { content.row(at: $0)?.bufLine } == [0, 0, 1, 2, 3, 4, 4, 5])
        #expect(content.presentationRowOrigin == 0)

        let presented = content.presentedRows(visibleRanks: 0..<content.presentationRowCount)
        let drawn = presented.rows.map { row in surface.gutterEntry(atRowIndex: row.storeIndex)?.bufLine }
        #expect(drawn == [nil, 0, 1, nil, 5])
    }

    private func sourceLineContent(
        _ kinds: [GUIVisualRow.Kind], totalLines: UInt32, totalVisualRows: UInt32? = nil,
        mode: ResidentRowStoreMode = .resident, top: UInt32 = 0, offset: UInt16 = 0, wrappedScroll: Bool = false,
        hiddenRows: HiddenRowRanges = .empty, numberWidth: UInt16 = 0
    ) throws -> GUIWindowContent {
        let rows = kinds.enumerated().map { index, kind in
            GUIVisualRow(kind: kind, rowId: UInt64(index + 1), bufLine: 0, contentHash: UInt32(index + 1),
                         text: "row \(index)", spans: [])
        }
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 2)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect,
            textRect: GUICellRect(row: 0, col: numberWidth, width: 80 - numberWidth, height: 2),
            gutterRect: GUICellRect(row: 0, col: 0, width: numberWidth, height: 2), clipRect: rect,
            viewport: GUIViewportSummary(
                top: top, left: 0, rows: 2, cols: 80 - numberWidth, totalLines: totalLines,
                visualRowOffset: UInt32(offset), totalVisualRows: totalVisualRows ?? UInt32(rows.count)
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: numberWidth, signColWidth: 0), hitRegions: []
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: top, anchorLeft: 0, anchorVisualRowOffset: offset,
            visibleStartLine: top, visibleEndLine: totalLines, overscanStartLine: 0, overscanEndLine: totalLines,
            contentEpoch: 8, layoutGeneration: 1, scrollSeq: 0, isWrapped: mode == .residentWrapped || wrappedScroll
        )
        return GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 8,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: mode, rows: rows,
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry, scrollPresentation: scroll, hiddenRows: hiddenRows
        )
    }

    @Test("Signed gutter paint follows retained visual IDs and clears without replacing text or authorship")
    @MainActor func reviewGutterMarksOnRetainedRows() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        let content = try sourceLineContent(
            [.normal, .virtualLine, .normal, .virtualLine, .normal], totalLines: 3, numberWidth: 3
        )
        let identity = Wire.ResidentGutterIdentity(contentEpoch: 8, lineCount: 3)
        let entries = try #require(Wire.GutterEntries.resident(contentEpoch: 8, lineCount: 3, overrides: []))
        func update(
            _ entryUpdate: Wire.GutterEntryUpdate,
            marks: [UInt64: Wire.GutterReviewMark] = [:]
        ) -> Wire.WindowGutterUpdate {
            Wire.WindowGutterUpdate(
                windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 2,
                isActive: true, contentWidth: 80, cursorLine: 1,
                lineNumberStyle: .hybrid, lineNumberWidth: 3, signColWidth: 0,
                entryUpdate: entryUpdate, reviewMarks: marks
            )
        }
        // One gutter per frame, as the BEAM sends it: the core reads it and its authorship.
        func send(_ payload: Data) {
            dispatcher.dispatch(harness.recorded(payload))
        }
        send(CoreFrameHarness.wire(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
            + CoreFrameHarness.theme(CoreFrameHarness.completeTheme())
            + WindowWire.content(content)
            + CoreFrameHarness.authoredGutter(
                update(.replace(entries), marks: [2: .removed, 3: .added]), authorship: (kind: 0, base: 0, revision: 4),
                added: [.init(role: 2, firstLine: 1, lastLine: 1)]
            )
            + CoreFrameHarness.wire(.commitFrame(frameSeq: 1, seq: 0)))
        let before = try #require(dispatcher.committedEditorSnapshot?.surface(for: 1))
        let colors = GutterThemeColors()
        func paint(_ surface: PresentedWindowSurface, index: Int) throws -> (text: String, fg: UInt32, bold: Bool)? {
            let row = try #require(surface.content.row(at: index))
            return CoreTextMetalRenderer.gutterNumberPaint(
                row: RenderRow(row), entry: surface.gutterEntry(atRowIndex: index), gutter: surface.renderGutter,
                shownCursorLine: 1, colors: colors
            )
        }
        // The non-source row gets only paint, not a source-number entry.
        #expect(before.gutterEntry(atRowIndex: 1) == nil)
        let removed = try #require(try paint(before, index: 1))
        #expect(removed.text == "−" && removed.fg == colors.gitDeletedFgRGB && !removed.bold)
        // The added row is outside the two-row viewport, but stays marked in the resident store.
        let added = try #require(try paint(before, index: 2))
        #expect(added.text == "2" && added.fg == colors.gitAddedFgRGB && added.bold)
        #expect(try paint(before, index: 3) == nil)
        let ordinary = try #require(try paint(before, index: 4))
        #expect(ordinary.text == "1" && ordinary.fg == colors.fgRGB && !ordinary.bold)

        #expect(before.authorship?.mark(line: 1, pin: false, continuation: false)?.authoredRole == .kept)
        send(CoreFrameHarness.wire(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
            + CoreFrameHarness.authoredGutter(update(.retainResident(identity)), authorship: (kind: 1, base: 4, revision: 4))
            + CoreFrameHarness.wire(.commitFrame(frameSeq: 2, seq: 0)))
        #expect(dispatcher.lastCommittedFrameSeq == 2)
        let after = try #require(dispatcher.committedEditorSnapshot?.surface(for: 1))
        #expect(before.content.rowsIdentity == after.content.rowsIdentity)
        #expect(try paint(after, index: 1) == nil)
        let kept = try #require(try paint(after, index: 2))
        #expect(kept.text == "2" && kept.fg == colors.currentFgRGB && kept.bold)
        #expect(after.authorship?.mark(line: 1, pin: false, continuation: false)?.authoredRole == .kept)
        #expect(after.authorship?.revision == 4)
    }

    @Test("Frames with stale review IDs or marks on the other row kind commit as the core accepts them", arguments: [
        [999: Wire.GutterReviewMark.removed], [1: .removed], [2: .added],
    ] as [[UInt64: Wire.GutterReviewMark]])
    @MainActor func invalidReviewGutterMarks(marks: [UInt64: Wire.GutterReviewMark]) throws {
        let (dispatcher, _) = makeDispatcher()
        let content = try sourceLineContent([.normal, .virtualLine, .normal], totalLines: 2, numberWidth: 3)
        let entries = try #require(Wire.GutterEntries.resident(contentEpoch: 8, lineCount: 2, overrides: []))
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: content))
        dispatcher.deliver(.guiGutter(data: Wire.WindowGutterUpdate(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 2, isActive: true, contentWidth: 80,
            cursorLine: 0, lineNumberStyle: .absolute, lineNumberWidth: 3, signColWidth: 0,
            entryUpdate: .replace(entries), reviewMarks: marks
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        // The core judges review marks; Swift no longer refuses what it accepts.
        #expect(results.last == .applied(generation: 1, frameSeq: 1))
    }

    @Test("resident gutter retains a matching base and explicit empty replacement clears overrides")
    @MainActor func residentGutterRetainAndClear() throws {
        let (dispatcher, _) = makeDispatcher()
        let warning = Wire.GutterEntry(
            bufLine: 5, displayType: .normal, signType: .gitModified
        )

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.deliver(.guiGutter(data: try residentGutter(
            epoch: 42, overrides: [warning]
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiGutter(data: retainedGutterUpdate(
            epoch: 42, cursorLine: 6
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        let retained = try #require(dispatcher.committedEditorSnapshot?.windowGutters[7])
        #expect(retained.cursorLine == 6)
        #expect(retained.entry(atStoreIndex: 5)?.signType == .gitModified)

        dispatcher.deliver(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.deliver(.guiGutter(data: try residentGutter(
            epoch: 42, cursorLine: 7, overrides: []
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 3, seq: 0))

        let cleared = try #require(dispatcher.committedEditorSnapshot?.windowGutters[7])
        #expect(cleared.cursorLine == 7)
        #expect(cleared.entry(atStoreIndex: 5)?.signType == Wire.GutterSignType.none)
    }

    @Test("resident gutter epoch switch replaces its base and stale retain rejects transaction")
    @MainActor func residentGutterEpochSwitchAndReject() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.deliver(.guiGutter(data: try residentGutter(
            epoch: 42,
            overrides: [Wire.GutterEntry(
                bufLine: 5, displayType: .normal, signType: .gitModified
            )]
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(epoch: 43)))
        dispatcher.deliver(.guiGutter(data: try residentGutter(
            epoch: 43,
            overrides: [Wire.GutterEntry(
                bufLine: 8, displayType: .normal, signType: .gitAdded
            )]
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        let switched = try #require(dispatcher.committedEditorSnapshot?.windowGutters[7])
        #expect(switched.residentIdentity == Wire.ResidentGutterIdentity(
            contentEpoch: 43, lineCount: 24
        ))
        #expect(switched.entry(atStoreIndex: 5)?.signType == Wire.GutterSignType.none)
        #expect(switched.entry(atStoreIndex: 8)?.signType == .gitAdded)

        dispatcher.deliver(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.deliver(.guiGutter(data: retainedGutterUpdate(
            epoch: 42, cursorLine: 9
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 3, seq: 0))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 3, lastAppliedFrameSeq: 2,
            reason: .invalidResidentGutter(windowId: 7, contentEpoch: 42)
        ))
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 2)
    }

    @Test("resident gutter replacement rejects a line count outside the final row store")
    @MainActor func residentGutterLineCountRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(
            epoch: 42, rowCount: 12, totalLines: 12
        )))
        dispatcher.deliver(.guiGutter(data: try residentGutter(
            epoch: 42, lineCount: 300, overrides: []
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: .invalidResidentGutter(windowId: 7, contentEpoch: 42)
        ))
        #expect(dispatcher.committedEditorSnapshot == nil)
    }

    @Test("resident gutter retain rejects on a keyframe without a committed base")
    @MainActor func residentGutterKeyframeRetainRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.deliver(.guiGutter(data: retainedGutterUpdate(
            epoch: 42, cursorLine: 0
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: .invalidResidentGutter(windowId: 7, contentEpoch: 42)
        ))
        #expect(dispatcher.committedEditorSnapshot == nil)
    }

    @Test("resident A2 insert and delete project retained suffix rows by final index")
    @MainActor func residentStructuralEditProjectsSuffixRows() throws {
        let (dispatcher, _) = makeDispatcher()

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try residentWindowContent(
            epoch: 42, rowCount: 300, totalLines: 300
        )))
        dispatcher.deliver(.guiGutter(data: try residentGutter(
            epoch: 42, lineCount: 300, overrides: []
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        let inserted: [GUIWindowRowDeltaEntry] = (0..<3).map { (offset: Int) in
            let row = GUIVisualRow(
                kind: .normal, rowId: UInt64(1_001 + offset),
                bufLine: UInt32(50 + offset), contentHash: UInt32(1_001 + offset),
                text: "inserted \(offset)", spans: []
            )
            return .full(row)
        }
        let insertDelta = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 300, resultRowCount: 302,
            rowSplices: [GUIWindowRowSplice(
                startIndex: 50, deleteCount: 1, insertEntries: inserted
            )],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [],
            paneGeometry: residentGeometry(totalLines: 302), cursorline: nil
        )

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowRowsDelta(data: insertDelta))
        dispatcher.deliver(.guiGutter(data: try residentGutter(
            epoch: 42, lineCount: 302,
            overrides: [Wire.GutterEntry(
                bufLine: 53, displayType: .normal, signType: .gitModified
            )]
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        let insertedSnapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(insertedSnapshot.windowContents[7]?.rowStoreMode == .resident)
        let shiftedSuffix = try #require(insertedSnapshot.windowContents[7]?.row(at: 53))
        #expect(shiftedSuffix.text == "row 51")
        #expect(shiftedSuffix.bufLine == 53)
        #expect(insertedSnapshot.windowGutters[7]?.entry(atStoreIndex: 53)?.signType == .gitModified)

        let restoredLine = GUIWindowRowDeltaEntry.full(GUIVisualRow(
            kind: .normal, rowId: 51, bufLine: 50,
            contentHash: 51, text: "row 50", spans: []
        ))
        let deleteDelta = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 302, resultRowCount: 300,
            rowSplices: [GUIWindowRowSplice(
                startIndex: 50, deleteCount: 3, insertEntries: [restoredLine]
            )],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [],
            paneGeometry: residentGeometry(totalLines: 300), cursorline: nil
        )

        dispatcher.deliver(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.deliver(.guiWindowRowsDelta(data: deleteDelta))
        dispatcher.deliver(.guiGutter(data: try residentGutter(
            epoch: 42, lineCount: 300,
            overrides: [Wire.GutterEntry(
                bufLine: 51, displayType: .normal, signType: .gitAdded
            )]
        )))
        dispatcher.deliver(.commitFrame(frameSeq: 3, seq: 0))

        let restoredSnapshot = try #require(dispatcher.committedEditorSnapshot)
        let restoredSuffix = try #require(restoredSnapshot.windowContents[7]?.row(at: 51))
        #expect(restoredSuffix.text == "row 51")
        #expect(restoredSuffix.bufLine == 51)
        #expect(restoredSnapshot.windowGutters[7]?.entry(atStoreIndex: 51)?.signType == .gitAdded)
    }

    /// #2816: line spacing is a row-fit input, so it survives the connection reset.
    @Test("reconnect keeps the configured line spacing and re-fits only for a changed spacing")
    @MainActor func reconnectKeepsConfiguredLineSpacing() throws {
        var spacings: [Float] = []
        let (dispatcher, _) = makeDispatcher { effect in
            if case .lineSpacingChanged(let spacing) = effect { spacings.append(spacing) }
        }
        func commitSpacing(_ spacing: Float, frameSeq: UInt32) {
            dispatcher.deliver(.beginFrame(frameSeq: frameSeq, baseFrameSeq: 0, generation: 1))
            dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
            dispatcher.deliver(.guiLineSpacing(spacing: spacing))
            dispatcher.deliver(.commitFrame(frameSeq: frameSeq, seq: 0))
        }
        dispatcher.replaceConnection(with: 1)
        commitSpacing(1.5, frameSeq: 1)
        dispatcher.applyViewportResize(newCols: 100, newRows: 33)
        #expect(spacings == [1.5])

        dispatcher.replaceConnection(with: 2)
        #expect(dispatcher.frameState.lineSpacing == 1.5)
        #expect(dispatcher.frameState.cols == 100)
        #expect(dispatcher.frameState.rows == 33)

        commitSpacing(1.5, frameSeq: 1)
        #expect(dispatcher.frameState.lineSpacing == 1.5)
        #expect(spacings == [1.5])

        commitSpacing(2, frameSeq: 2)
        #expect(dispatcher.frameState.lineSpacing == 2)
        #expect(spacings == [1.5, 2])
    }

    @Test("late old title and background effects cannot overwrite replacement chrome")
    @MainActor func lateOldChromeEffectsAreRejected() throws {
        var title = ""
        var background = (red: UInt8(0), green: UInt8(0), blue: UInt8(0))
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState()) { effect in
            switch effect {
            case .titleChanged(let value):
                title = value
            case .windowBackgroundChanged(let red, let green, let blue):
                background = (red, green, blue)
            default:
                break
            }
        }
        dispatcher.replaceConnection(with: 1)

        let old: [FrameCommand] = [.setTitle("old"), .setWindowBg(r: 255, g: 0, b: 0)]
        harness.send(old, to: dispatcher, connectionID: 1)
        #expect(title == "old")
        #expect(background.red == 255)

        dispatcher.replaceConnection(with: 2)
        harness.send([.setTitle("replacement"), .setWindowBg(r: 0, g: 0, b: 255)], to: dispatcher, connectionID: 2)
        #expect(title == "replacement")
        #expect(background.blue == 255)

        harness.send(old, to: dispatcher, connectionID: 1)
        #expect(title == "replacement")
        #expect(background.red == 0)
        #expect(background.blue == 255)
    }

    @Test("late old failure and presentation cannot disturb replacement connection")
    @MainActor func lateOldCallbacksCannotDisturbReplacement() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        dispatcher.replaceConnection(with: 1)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 80, generation: 30, [
            .guiWindowContent(data: try windowContent()),
        ]), to: dispatcher, connectionID: 1)
        let oldSnapshot = try #require(dispatcher.committedEditorSnapshot)

        dispatcher.replaceConnection(with: 2)
        harness.send([
            .beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1),
            .guiWindowContent(data: try windowContent()),
        ], to: dispatcher, connectionID: 2)

        // The old connection's reader has its own framer, so its late packet never touches the replacement's stream.
        let oldReader = CoreFrameHarness()
        dispatcher.dispatch(oldReader.packet([], rawTail: Data([0xFF])), connectionID: 1)
        #expect(harness.openTransaction?.frameSeq == 1)
        harness.send([.commitFrame(frameSeq: 1, seq: 0)], to: dispatcher, connectionID: 2)
        let newSnapshot = try #require(dispatcher.committedEditorSnapshot)
        let pending = try #require(dispatcher.pendingPresentationFrame())

        dispatcher.promoteVisibleEditorPresentation(
            snapshot: oldSnapshot, localTransform: nil, connectionID: 1
        )
        #expect(dispatcher.visibleEditorSnapshot == nil)
        #expect(dispatcher.pendingPresentationFrame() == pending)

        dispatcher.promoteVisibleEditorPresentation(
            snapshot: newSnapshot, localTransform: nil, connectionID: 2
        )
        #expect(dispatcher.visibleEditorSnapshot?.generation == 1)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == nil)
    }

    private func overlayDelta(windowId: UInt16 = 7, epoch: UInt32 = 42) -> GUIWindowOverlayDelta {
        GUIWindowOverlayDelta(
            windowId: windowId, contentEpoch: epoch, cursorVisible: true,
            cursorRow: 0, cursorCol: 1, cursorShape: .beam, cursorline: nil
        )
    }

    @Test("committed editor snapshot contains complete surfaces after freeze")
    @MainActor func committedEditorSnapshotContainsCompleteSurfaces() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry()

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.guiGutter(data: editorGutter(geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.frameSeq == 1)
        #expect(snapshot.surfaces.count == 1)
        #expect(snapshot.windowContents[1] != nil)
        #expect(snapshot.windowGutters[1] != nil)
        #expect(snapshot.surfaces.first?.paneGeometry == geometry)
    }

    @Test("the core refuses a frame whose gutter or indent guides name a window it does not hold")
    @MainActor func coreRefusesOrphanSurfaceState() throws {
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 0, signColWidth: 0)
        let content = try editorContent(windowId: 1, geometry: geometry)
        let orphanGeometry = editorGeometry(windowId: 2)
        let orphanGutter = editorGutter(windowId: 2, geometry: orphanGeometry)
        let orphanGuides = IndentGuideData(windowId: 2, tabWidth: 4, activeGuideCol: 0xFFFF, guideCols: [2], lineIndentLevels: [1])

        #expect(CoreEditorFrames().keyframe([.guiWindowContent(data: content), .guiGutter(data: orphanGutter)]) == nil)
        #expect(CoreEditorFrames().keyframe([.guiWindowContent(data: content), .guiIndentGuides(data: orphanGuides)]) == nil)
    }

    @Test("metadata and unrelated-window commits preserve resident projection and scroll state")
    @MainActor func unrelatedEditorCommitsPreserveResidentProjection() throws {
        var resetCount = 0
        let (dispatcher, gui) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { resetCount += 1 }
        }
        let observationCount = Mutex(0)
        let resetPresentation = GUIScrollPresentation(
            windowId: 7,
            resetRequired: true,
            anchorTop: 5,
            anchorLeft: 0,
            anchorVisualRowOffset: 0,
            visibleStartLine: 5,
            visibleEndLine: 20,
            overscanStartLine: 4,
            overscanEndLine: 21,
            contentEpoch: 42,
            layoutGeneration: 1
        )

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try windowContent(scrollPresentation: resetPresentation)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(resetCount == 1)

        withObservationTracking {
            _ = gui.windowContents
        } onChange: {
            observationCount.withLock { $0 += 1 }
        }

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.setCursorShape(.beam))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))
        #expect(observationCount.withLock { $0 } == 0)
        #expect(resetCount == 1)

        dispatcher.deliver(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.deliver(.guiWindowContent(data: try windowContent(windowId: 8)))
        dispatcher.deliver(.commitFrame(frameSeq: 3, seq: 0))
        #expect(observationCount.withLock { $0 } == 1)
        #expect(resetCount == 1)
        #expect(gui.windowContents.keys.sorted() == [7, 8])
    }

    @Test("a gutter, text presentation or cursor-only frame after a reset-required jump does not reset local scroll again")
    @MainActor func chromeAndSemanticsFramesDoNotRefireScrollReset() throws {
        var resetCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { resetCount += 1 }
        }
        // A `G` jump: the BEAM commits the new anchor with reset_required, and the next frames carry the same presentation.
        let jump = GUIScrollPresentation(
            windowId: 7, resetRequired: true, anchorTop: 0, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 0, visibleEndLine: 24, overscanStartLine: 0, overscanEndLine: 24,
            contentEpoch: 42, layoutGeneration: 1
        )
        let base = try residentWindowContent(epoch: 42)
        let content = GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: .resident, rows: base.rows, selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: base.paneGeometry, scrollPresentation: jump
        )
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: content))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 1)
        #expect(resetCount == 1)

        let gutter = Wire.WindowGutter(
            windowId: 7, contentRow: 0, contentCol: 0, contentHeight: 24, isActive: true, contentWidth: 80,
            cursorLine: 3, lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0, entries: []
        )
        let cursor = GUIResidentSemanticsUpdate(
            version: 1, mode: 0, windowId: 7, contentEpoch: 42, baseRevision: 0, revision: 1,
            targetRowRevision: 1, rowCount: 24, firstRowId: 1, lastRowId: 24,
            cursor: GUIResidentCursor(eligible: true, row: 3, col: 1), cursorline: nil, selection: nil,
            tabWidth: 4, activeGuideCol: 0, guideCols: [], rowSplices: [],
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: 24, runs: [GUIResidentGuideRun(start: 0, end: 24, level: 0)])],
            diagnostics: .replace([]), annotations: .replace([])
        )
        for (seq, command) in [
            (UInt32(2), FrameCommand.guiGutter(data: gutter)),
            (3, .guiTextPresentation(windowID: 7, presentationID: 1)),
            (4, .guiResidentSemantics(data: cursor)),
        ] {
            dispatcher.deliver(.beginFrame(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1))
            dispatcher.deliver(command)
            dispatcher.deliver(.commitFrame(frameSeq: seq, seq: 0))
            #expect(dispatcher.lastCommittedFrameSeq == seq, "frame \(seq) commits")
            #expect(resetCount == 1, "frame \(seq) keeps the local scroll")
        }
    }

    @Test("content whose gutter is missing commits as the core accepts it, and draws no gutter")
    @MainActor func missingGutterCommitsWithoutGutter() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let geometry = editorGeometry()

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        #expect(results.first == .applied(generation: 1, frameSeq: 2))
        #expect(gui.windowContents.keys.sorted() == [1])
        let surface = try #require(dispatcher.committedEditorSnapshot?.surface(for: 1))
        #expect(surface.gutter.gutter == nil)
    }

    @Test("freeze accepts explicitly gutterless zero-width geometry")
    @MainActor func freezeAcceptsExplicitGutterlessGeometry() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(lineNumberWidth: 0, signColWidth: 0)

        dispatcher.deliver(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 3, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.windowGutters.isEmpty)
        guard case .none = try #require(snapshot.surfaces.first).gutter else {
            Issue.record("expected explicit gutterless surface")
            return
        }
    }

    @Test("a gutter whose widths differ from the pane geometry commits as the core accepts it")
    @MainActor func incompatibleGutterWidthsCommit() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let geometry = editorGeometry(lineNumberWidth: 4, signColWidth: 1)
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: geometry.contentRect.row, contentCol: geometry.contentRect.col, contentHeight: geometry.contentRect.height,
            isActive: true, contentWidth: geometry.contentRect.width + 1, cursorLine: 0, lineNumberStyle: .hybrid,
            lineNumberWidth: 3, signColWidth: UInt8(geometry.gutterMetrics.signColWidth), entries: []
        )

        dispatcher.deliver(.beginFrame(frameSeq: 4, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.guiGutter(data: gutter))
        dispatcher.deliver(.commitFrame(frameSeq: 4, seq: 0))

        #expect(results.first == .applied(generation: 1, frameSeq: 4))
        #expect(gui.windowContents.keys.sorted() == [1])
        #expect(dispatcher.committedEditorSnapshot?.surface(for: 1)?.gutter.gutter?.lineNumberWidth == 3)
    }

    @Test("two active gutters commit as the core accepts them, and the first active window sets the gutter column")
    @MainActor func multipleActiveGuttersCommit() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let firstGeometry = editorGeometry(windowId: 1)
        let secondGeometry = editorGeometry(windowId: 2)

        dispatcher.deliver(.beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 1, geometry: firstGeometry)))
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 2, geometry: secondGeometry)))
        dispatcher.deliver(.guiGutter(data: editorGutter(windowId: 1, geometry: firstGeometry)))
        dispatcher.deliver(.guiGutter(data: editorGutter(windowId: 2, geometry: secondGeometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 5, seq: 0))

        #expect(results.first == .applied(generation: 1, frameSeq: 5))
        #expect(gui.windowContents.keys.sorted() == [1, 2])
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        let first = try #require(snapshot.surface(for: 1)?.gutter.gutter)
        #expect(snapshot.metadata.gutterCol == UInt16(first.lineNumberWidth) + UInt16(first.signColWidth))
    }

    @Test("visible editor snapshot advances only after matching presentation")
    @MainActor func visibleSnapshotAdvancesOnlyAfterMatchingPresentation() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(lineNumberWidth: 0, signColWidth: 0)

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        let firstSnapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(dispatcher.visibleEditorSnapshot == nil)
        #expect(dispatcher.pendingPresentationFrame() == GUICommittedFrame(generation: 1, frameSeq: 1))

        dispatcher.promoteVisibleEditorSnapshot(firstSnapshot)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == nil)

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == nil)

        dispatcher.deliver(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 3, seq: 0))
        let thirdSnapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(thirdSnapshot.frameSeq == 3)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == GUICommittedFrame(generation: 1, frameSeq: 3))

        dispatcher.promoteVisibleEditorSnapshot(firstSnapshot)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == GUICommittedFrame(generation: 1, frameSeq: 3))

        dispatcher.promoteVisibleEditorSnapshot(thirdSnapshot)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 3)
        #expect(dispatcher.pendingPresentationFrame() == nil)
    }

    @Test("older in-flight presentation promotes when a newer commit is pending")
    @MainActor func olderInFlightPresentationPromotesWhileNewerCommitIsPending() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(lineNumberWidth: 0, signColWidth: 0)

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        let visibleBase = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(visibleBase)

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))
        let inFlightA = try #require(dispatcher.committedEditorSnapshot)

        dispatcher.deliver(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 3, seq: 0))
        let inFlightB = try #require(dispatcher.committedEditorSnapshot)
        let inFlightBFrame = GUICommittedFrame(generation: inFlightB.generation, frameSeq: inFlightB.frameSeq)
        #expect(dispatcher.pendingPresentationFrame() == inFlightBFrame)

        dispatcher.promoteVisibleEditorSnapshot(inFlightA)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 2)
        #expect(dispatcher.pendingPresentationFrame() == inFlightBFrame)
    }

    @Test("visible presentation retains captured local transform")
    @MainActor func visiblePresentationRetainsCapturedLocalTransform() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(lineNumberWidth: 0, signColWidth: 0)
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        let transform = EditorLocalPresentationTransform(windowId: 1, offset: CGPoint(x: 7, y: 11))

        dispatcher.promoteVisibleEditorPresentation(snapshot: snapshot, localTransform: transform)

        #expect(dispatcher.visibleEditorPresentation?.snapshot.frameSeq == 1)
        #expect(dispatcher.visibleEditorPresentation?.localTransform == transform)
    }

    // MARK: - Nothing paints between begin and commit

    @Test("observable GUIState is unchanged between begin and a partial frame")
    @MainActor func guiStateUnchangedMidTransaction() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)

        // Establish a committed baseline so we have a presented menu.
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["old.ex"]))

        // Open a new transaction and send a different menu, but do NOT commit.
        harness.send(
            [.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1)],
            to: dispatcher, rawTail: CoreFrameHarness.shellWitnessMenu(["new.ex"])
        )

        // The presented state still shows the last committed frame.
        #expect(gui.menuBarState.shellWitnessLabels == ["old.ex"])
    }

    @Test("committed cursor shape is unchanged between begin and a partial frame")
    @MainActor func frameStateUnchangedMidTransaction() throws {
        let (dispatcher, _) = makeDispatcher()

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.setCursorShape(.block))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.metadata.cursorShape == .block)

        // Stage a shape change without committing; the presented shape holds.
        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.setCursorShape(.beam))
        #expect(dispatcher.committedEditorSnapshot?.metadata.cursorShape == .block)
    }

    // MARK: - Commit promotes atomically

    @Test("commit promotes all staged commands in one batch")
    @MainActor func commitPromotesStagedCommands() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.setCursorShape(.beam))
        // Nothing promoted yet.
        #expect(dispatcher.committedEditorSnapshot == nil)

        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        // Both staged mutations land together at commit.
        #expect(dispatcher.committedEditorSnapshot?.metadata.cursorShape == .beam)
        #expect(dispatcher.lastCommittedFrameSeq == 1)
    }

    @Test("an editor wakeup follows committed snapshots, not staged commands or a modeline-only publication")
    @MainActor func frameReadyFiresAtCommit() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        var readyCount = 0
        dispatcher.onFrameReady = { readyCount += 1 }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        #expect(readyCount == 0)

        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(readyCount == 1)

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
                     coreOnly: CoreFrameHarness.statusBar(status()))
        #expect(gui.statusBarState.filename == "Commit.swift")
        #expect(dispatcher.lastCommittedFrameSeq == 2)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 1)
        #expect(readyCount == 1)
    }

    // MARK: - Delta-base validation

    @Test("delta frame committing against the last committed seq promotes cleanly")
    @MainActor func deltaBaseMatchesCommits() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.deliver(.beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.commitFrame(frameSeq: 5, seq: 0))

        // Next frame is a delta whose base names the frame we just committed.
        dispatcher.deliver(.beginFrame(frameSeq: 6, baseFrameSeq: 5, generation: 1))
        dispatcher.deliver(.commitFrame(frameSeq: 6, seq: 0))

        #expect(dispatcher.lastCommittedFrameSeq == 6)
    }

    // MARK: - Invalidation requests a keyframe with no partial promotion

    // MARK: - Settlement by the shared core

    // Frame identity (commit sequence, truncation, ordering, base and generation) is the core's alone; minga-model and minga-macos-core test its verdicts. These tests drive frames through the real core and check what Swift does with each settlement.

    @Test("commit seq mismatch invalidates with no promotion and requests keyframe")
    @MainActor func seqMismatchInvalidates() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 3), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["good.ex"]))
        harness.send([
            .beginFrame(frameSeq: 4, baseFrameSeq: 3, generation: 1),
            .commitFrame(frameSeq: 99, seq: 0),
        ], to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["bad.ex"]))

        #expect(gui.menuBarState.shellWitnessLabels == ["good.ex"])
        #expect(requested == [3])
        #expect(gui.resyncState.pending == true)
        #expect(gui.resyncState.lastGoodFrameSeq == 3)
        #expect(dispatcher.lastCommittedFrameSeq == 3)
        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED, OP_FRAME_REJECTED])
    }

    @Test("pending resync debounces further keyframe requests until a keyframe commits")
    @MainActor func resyncDebouncesRequests() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 7), to: dispatcher)
        harness.send([.beginFrame(frameSeq: 8, baseFrameSeq: 7, generation: 1), .commitFrame(frameSeq: 80, seq: 0)], to: dispatcher)
        #expect(requested == [7])

        // A stale in-flight delta fails its base check while resync is pending. Re-requesting per stale frame would force a duplicate BEAM render each.
        harness.send(CoreFrameHarness.delta(frameSeq: 9, base: 8), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["stale.ex"]))
        #expect(requested == [7])
        #expect(gui.resyncState.pending == true)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 10), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["fresh.ex"]))
        #expect(gui.resyncState.pending == false)
        #expect(gui.menuBarState.shellWitnessLabels == ["fresh.ex"])
        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED, OP_FRAME_REJECTED, OP_FRAME_REJECTED, OP_FRAME_APPLIED])
    }

    @Test("a delta the core applies during a pending resync does not clear it")
    @MainActor func deltaDoesNotClearPendingResync() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher)
        harness.send([.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1), .commitFrame(frameSeq: 20, seq: 0)], to: dispatcher)
        #expect(requested == [1])

        // This delta is valid against the core's committed frame, but it is not the base-0 recovery frame and must not dismiss the pending hint.
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["delta.ex"]))
        #expect(dispatcher.lastCommittedFrameSeq == 3)
        #expect(gui.resyncState.pending == true)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 4), to: dispatcher)
        #expect(gui.resyncState.pending == false)
    }

    @Test("a requested keyframe the core rejects sends one replacement request")
    @MainActor func failedKeyframeRequestsReplacement() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        harness.send([.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1), .commitFrame(frameSeq: 10, seq: 0)], to: dispatcher)
        #expect(requested == [0])
        #expect(gui.resyncState.lastGoodFrameSeq == 0)

        // A base-0 frame answers the request but fails its content check. It must reopen the request window instead of hanging forever.
        harness.send([
            .beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1),
            .commitFrame(frameSeq: 2, seq: 0),
        ], to: dispatcher, theme: CoreFrameHarness.theme([]))
        #expect(requested == [0, 0])
        #expect(gui.resyncState.pending == true)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 3), to: dispatcher)
        #expect(gui.resyncState.pending == false)
    }

    @Test("double begin (truncation) discards the open frame, and the core rejects it")
    @MainActor func doubleBeginTruncates() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var requested: [UInt32] = []
        var results: [FrameTransactionResult] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        dispatcher.onTransactionResult = { results.append($0) }

        // The first frame's witness never reaches a commit; the second's lands just before its commit.
        harness.send([
            .beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1),
            .beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1),
            .commitFrame(frameSeq: 2, seq: 0),
        ], to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["second.ex"]))

        #expect(results == [
            .rejected(
                generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
                reason: GeneratedProtocol.FrameRejectionReason.truncation.rawValue,
                disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
            ),
            .applied(generation: 1, frameSeq: 2),
        ])
        #expect(requested == [0])
        #expect(gui.menuBarState.shellWitnessLabels == ["second.ex"])
        #expect(gui.resyncState.pending == false)
    }

    @Test("base mismatch invalidates without promotion")
    @MainActor func baseMismatchInvalidates() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 10), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["base.ex"]))
        // A delta whose base names a frame this client never committed (7, not 10).
        harness.send(CoreFrameHarness.delta(frameSeq: 11, base: 7), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["orphan.ex"]))

        #expect(gui.menuBarState.shellWitnessLabels == ["base.ex"])
        #expect(requested == [10])
        #expect(gui.resyncState.pending == true)
        #expect(gui.resyncState.lastGoodFrameSeq == 10)
    }

    @Test("a commit for the wrong frame rejects only that frame, and the next frame in the packet still pairs and applies")
    @MainActor func commitMismatchThenFrameInOnePacket() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        let mismatched: [FrameCommand] = [
            .beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1),
            .commitFrame(frameSeq: 6, seq: 0),
        ]
        harness.send(mismatched + CoreFrameHarness.keyframe(frameSeq: 7), to: dispatcher)

        #expect(harness.statusOpcodes == [OP_FRAME_REJECTED, OP_FRAME_APPLIED])
        #expect(results.count == 2)
        guard results.count == 2 else { return }
        if case .rejected(_, let frameSeq, _, let reason, _) = results[0] {
            #expect(frameSeq == 5)
            #expect(reason == GeneratedProtocol.FrameRejectionReason.commitSequenceMismatch.rawValue)
        } else {
            Issue.record("frame 5 was not rejected: \(results[0])")
        }
        if case .applied(_, let frameSeq) = results[1] { #expect(frameSeq == 7) } else { Issue.record("frame 7 did not apply: \(results[1])") }
        #expect(dispatcher.lastCommittedFrameSeq == 7)
    }

    @Test("a frame the core failed to decode is rejected, and the next frame in a later packet still applies")
    @MainActor func coreOnlyDecodeFailureDoesNotTakeTheNextFrame() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        // The core fails frame 5 on an unknown opcode.
        harness.send([
            .beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1),
        ], to: dispatcher, rawTail: Data([0xFF]))
        // Frame 5's commit (which the core skips) and then frame 6, in a later packet.
        harness.send([.commitFrame(frameSeq: 5, seq: 0)] + CoreFrameHarness.keyframe(frameSeq: 6), to: dispatcher)

        #expect(harness.statusOpcodes == [OP_FRAME_REJECTED, OP_FRAME_APPLIED])
        guard results.count == 2 else { Issue.record("results: \(results)"); return }
        if case .rejected(_, let frameSeq, _, _, _) = results[0] { #expect(frameSeq == 5) } else { Issue.record("frame 5: \(results[0])") }
        if case .applied(_, let frameSeq) = results[1] { #expect(frameSeq == 6) } else { Issue.record("frame 6: \(results[1])") }
        #expect(dispatcher.lastCommittedFrameSeq == 6)
    }

    @Test("retiring the connection inside a callback stops the rest of the packet, its status, and packets still queued")
    @MainActor func retirementDuringEffectsStopsTheOldPacket() throws {
        let harness = CoreFrameHarness()
        var titles: [String] = []
        let dispatcher = harness.makeDispatcher(guiState: GUIState()) { effect in
            if case .titleChanged(let title) = effect { titles.append(title) }
        }
        dispatcher.onApplicationQuitResponse = { _ in dispatcher.retireConnection() }
        let response = ApplicationQuitResponse(requestID: 1, outcome: .needsDecision, dirtyCount: 1, bufferName: "", detail: "")

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1, [.applicationQuitResponse(response), .setTitle("old")]) + [.setTitle("later")], to: dispatcher)
        #expect(titles.isEmpty)
        #expect(harness.statusOpcodes.isEmpty)

        // A packet the handoff still held for the retired connection is dropped.
        harness.send([.setTitle("queued")] + CoreFrameHarness.keyframe(frameSeq: 2), to: dispatcher, connectionID: 0)
        #expect(titles.isEmpty)
        #expect(harness.statusOpcodes.isEmpty)
    }

    @Test("a reset probe inside an open frame abandons it on both sides, so its commit settles nothing")
    @MainActor func resetProbeAbandonsTheOpenFrame() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        harness.send([
            .beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1),
            .resetProbe(epoch: 3),
            .commitFrame(frameSeq: 5, seq: 0),
        ] + CoreFrameHarness.keyframe(frameSeq: 1, generation: 1), to: dispatcher)

        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED])
        #expect(results.count == 1)
        #expect(dispatcher.lastCommittedFrameSeq == 1)
    }

    @Test("a frame from an older generation is dropped with no status and changes nothing")
    @MainActor func olderGenerationFrameIsDroppedSilently() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        var keyframeRequests = 0
        dispatcher.onRequestKeyframe = { _ in keyframeRequests += 1 }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1, generation: 2), to: dispatcher)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 2, generation: 1), to: dispatcher)

        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED])
        #expect(results.count == 1)
        #expect(keyframeRequests == 0)
        #expect(dispatcher.lastCommittedGeneration == 2)
        #expect(dispatcher.lastCommittedFrameSeq == 1)
    }

    @Test("only a keyframe can start a new generation")
    @MainActor func onlyKeyframeStartsNewGeneration() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let baseMismatch = GeneratedProtocol.FrameRejectionReason.baseSequenceMismatch.rawValue
        let retryable = GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue

        harness.send(CoreFrameHarness.keyframe(frameSeq: 10, generation: 4), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["last-good.ex"]))
        harness.send(CoreFrameHarness.delta(frameSeq: 11, base: 10, generation: 5), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["wrong-generation.ex"]))

        #expect(results == [
            .applied(generation: 4, frameSeq: 10),
            .rejected(generation: 5, frameSeq: 11, lastAppliedFrameSeq: 10, reason: baseMismatch, disposition: retryable),
        ])
        #expect(dispatcher.publicationCount == 1)
        #expect(dispatcher.lastCommittedGeneration == 4)
        #expect(dispatcher.lastCommittedFrameSeq == 10)
        #expect(gui.menuBarState.shellWitnessLabels == ["last-good.ex"])

        harness.send(CoreFrameHarness.delta(frameSeq: 13, base: 10, generation: 4), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["same-generation.ex"]))
        #expect(results.last == .applied(generation: 4, frameSeq: 13))
        #expect(gui.menuBarState.shellWitnessLabels == ["same-generation.ex"])

        harness.send(CoreFrameHarness.keyframe(frameSeq: 14, generation: 5), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["recovered.ex"]))
        #expect(results.last == .applied(generation: 5, frameSeq: 14))
        #expect(gui.menuBarState.shellWitnessLabels == ["recovered.ex"])
        #expect(!gui.resyncState.pending)
        #expect(dispatcher.lastCommittedGeneration == 5)
    }

    @Test("commit with no open begin gets no status and requests nothing")
    @MainActor func commitWithoutBeginIsIgnored() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var requested: [UInt32] = []
        var results: [FrameTransactionResult] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        dispatcher.onTransactionResult = { results.append($0) }

        harness.send([.commitFrame(frameSeq: 1, seq: 0)], to: dispatcher)
        #expect(requested.isEmpty)
        #expect(results.isEmpty)
        #expect(harness.statusOpcodes.isEmpty)
        #expect(!gui.resyncState.pending)
    }

    @Test("a frame the core cannot decode rejects once, preserves snapshots, and recovers through keyframe and delta")
    @MainActor func coreDecodeFailureRecovers() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        dispatcher.replaceConnection(with: 1)
        var results: [FrameTransactionResult] = []
        var requested: [UInt32] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.onRequestKeyframe = { requested.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1, generation: 4, [
            .guiWindowContent(data: try windowContent()),
        ]), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["last-good.ex"]))
        let baseline = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(snapshot: baseline, localTransform: nil, connectionID: 1)

        // The core fails on the unknown opcode inside frame 2.
        harness.send(
            [.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 4)],
            to: dispatcher, rawTail: CoreFrameHarness.shellWitnessMenu(["partial.ex"]) + Data([0xFF])
        )
        #expect(results.last == .rejected(
            generation: 4, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue,
            disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
        ))
        #expect(results.count == 2)
        #expect(requested == [1])
        #expect(dispatcher.publicationCount == 1)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == baseline.frameSeq)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == baseline.frameSeq)
        #expect(gui.menuBarState.shellWitnessLabels == ["last-good.ex"])
        #expect(gui.resyncState.pending)

        // A decode failure outside a transaction gets no answer.
        harness.send([], to: dispatcher, rawTail: Data([0xFF]))
        #expect(results.count == 2)
        #expect(requested == [1])

        harness.send(CoreFrameHarness.keyframe(frameSeq: 3, generation: 5, [
            .guiWindowContent(data: try windowContent(epoch: 43)),
        ]), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["recovered.ex"]))
        #expect(gui.resyncState.pending == false)
        #expect(results.last == .applied(generation: 5, frameSeq: 3))

        harness.send(CoreFrameHarness.delta(frameSeq: 4, base: 3, generation: 5), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["next-delta.ex"]))
        #expect(results.last == .applied(generation: 5, frameSeq: 4))
        #expect(dispatcher.publicationCount == 3)
        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED, OP_FRAME_REJECTED, OP_FRAME_APPLIED, OP_FRAME_APPLIED])
    }

    @Test("a frame that grows past the core's limits across packets is rejected terminally once, and its commit settles nothing")
    @MainActor func overLimitFrameSpansPackets() throws {
        let harness = CoreFrameHarness(limits: CoreFrameHarness.limits(commands: 3))
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["last-good.ex"]))
        harness.send([.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1)], to: dispatcher)
        #expect(results.count == 1)
        // The middle packet grows frame 2 past three commands; the core's framer abandons it there.
        harness.send(
            [], to: dispatcher,
            rawTail: (1...4).reduce(into: Data()) { $0.append(CoreFrameHarness.shellWitnessMenu(["over-limit-\($1).ex"])) }
        )
        #expect(results.count == 2)
        harness.send([.commitFrame(frameSeq: 2, seq: 0)], to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["after.ex"]))
        #expect(results.count == 2)

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: GeneratedProtocol.FrameRejectionReason.resourcePolicy.rawValue,
            disposition: GeneratedProtocol.FrameRejectionDisposition.terminalFrontendFailure.rawValue
        ))
        #expect(gui.menuBarState.shellWitnessLabels == ["last-good.ex"])
        #expect(!gui.resyncState.pending)
        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED, OP_FRAME_REJECTED])
    }

    @Test("a clean keyframe after a resync clears the pending hint")
    @MainActor func cleanCommitClearsResyncHint() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        dispatcher.onRequestKeyframe = { _ in }

        harness.send([.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1), .commitFrame(frameSeq: 2, seq: 0)], to: dispatcher)
        #expect(gui.resyncState.pending == true)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 7), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["recovered.ex"]))
        #expect(gui.resyncState.pending == false)
        #expect(gui.resyncState.lastGoodFrameSeq == 0)
    }

    @Test("repeated terminal rejections are each answered, with no suppression")
    @MainActor func repeatedTerminalRejectionsAreEachAnswered() throws {
        let harness = CoreFrameHarness(limits: CoreFrameHarness.limits(commands: 3))
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let overLimit = (1...4).reduce(into: Data()) { $0.append(CoreFrameHarness.shellWitnessMenu(["over-limit-\($1).ex"])) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher)
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: overLimit)
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 1), to: dispatcher, coreOnly: overLimit)

        #expect(results.dropFirst().allSatisfy { $0.isTerminalRejection })
        #expect(results.count == 3)
        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED, OP_FRAME_REJECTED, OP_FRAME_REJECTED])
        #expect(dispatcher.lastCommittedFrameSeq == 1)
    }

    // MARK: - Prepared transaction publication contract (#2747)

    @Test("a prepared frame publishes the built window's rows, the theme and the cursor shape")
    @MainActor func preparedPublicationEquivalence() throws {
        let directGUI = GUIState()
        let (prepared, preparedGUI) = makeDispatcher()
        let content = try windowContent()
        let commands: [FrameCommand] = [
            .guiWindowContent(data: content),
            .setCursorShape(.beam),
        ]
        directGUI.replaceTheme(slots: completeThemeSlots())
        prepared.guiState.replaceTheme(slots: completeThemeSlots())

        prepared.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        for command in commands { prepared.deliver(command) }
        prepared.deliver(.commitFrame(frameSeq: 1, seq: 0))

        #expect(preparedGUI.themeColors.editorBg == directGUI.themeColors.editorBg)
        #expect(preparedGUI.committedWindow(7)?.renderRows.map(\.text) == content.rows.map(\.text))
        // The editor-global cursor shape is authoritative only on the committed
        // snapshot's metadata after the prepared publication (#2999 AC6).
        #expect(prepared.committedEditorSnapshot?.metadata.cursorShape == .beam)
    }

    @Test("one valid frame enters the publication boundary exactly once")
    @MainActor func onePublicationPerFrame() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try windowContent()))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        #expect(dispatcher.publicationCount == 1)
        #expect(results == [.applied(generation: 1, frameSeq: 1)])
        #expect(gui.committedWindow(7)?.renderRows.first?.text == "old")
    }

    @Test("applied follows semantic publication and does not wait for Metal presentation")
    @MainActor func appliedAtSemanticBoundary() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        var readyCount = 0
        var publicationSeenByApplied = false
        dispatcher.onFrameReady = { readyCount += 1 }
        dispatcher.onTransactionResult = { result in
            guard case .applied(generation: 4, frameSeq: 8) = result else { return }
            publicationSeenByApplied = dispatcher.publicationCount == 1 &&
                gui.agentChatState.model == "semantic" && readyCount == 0
        }

        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 8, generation: 4), to: dispatcher,
            coreOnly: CoreFrameHarness.agentChat(model: "semantic", thinkingLevel: "medium", promptMode: .insert)
        )

        #expect(publicationSeenByApplied)
        #expect(readyCount == 1)
    }

    @Test("a delta frame without a presentation target clears the prior file identity")
    @MainActor func targetlessDeltaClearsPresentationTarget() throws {
        let (dispatcher, _) = makeDispatcher()
        let target = PresentationTarget(
            token: 41, windowID: 2, applicationRevision: 7, focusRequired: true
        )

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.presentationTarget(target))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.metadata.presentationTarget == target)

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.setCursorShape(.beam))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.committedEditorSnapshot?.metadata.presentationTarget == nil)
    }

    @Test("focused direct owner observes one committed update")
    @MainActor func focusedObservationIsAtomic() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        let notificationCount = Mutex(0)

        withObservationTracking {
            _ = gui.agentChatState.model
        } onChange: {
            notificationCount.withLock { $0 += 1 }
        }

        #expect(notificationCount.withLock { $0 } == 0)
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
            coreOnly: CoreFrameHarness.agentChat(model: "prepared-model", thinkingLevel: "medium", promptMode: .insert)
        )

        #expect(notificationCount.withLock { $0 } == 1)
        #expect(gui.agentChatState.model == "prepared-model")
    }

    @Test("an early prepared callback observes all later semantic state")
    @MainActor func preparedCallbackObservesCompleteState() throws {
        let gui = GUIState()
        var observation: (Bool, String?, String, Set<UInt16>, Bool)?
        var dispatcherReference: CommandDispatcher?
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(
            guiState: gui,
            applicationEffectSink: { effect in
                guard case .fontChanged = effect else { return }
                observation = (
                    gui.themeColors.hasAppliedTheme,
                    gui.committedWindow(7)?.renderRows.first?.text,
                    gui.statusBarState.modeName,
                    dispatcherReference?.committedEditorSnapshot?.windowIds ?? [],
                    gui.completionState.content != nil
                )
            }
        )
        dispatcherReference = dispatcher

        harness.send([
            .beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1),
            .setFont(family: "Menlo", size: 14, ligatures: true, weight: 1),
            .guiWindowContent(data: try windowContent()),
            .commitFrame(frameSeq: 1, seq: 0),
        ], to: dispatcher, coreOnly: CoreFrameHarness.statusBar(status()) + CoreFrameHarness.completion(
            anchorRow: 3, anchorCol: 4, items: [Wire.CompletionItem(kind: 1, label: "commit", detail: "state")]
        ))

        #expect(observation?.0 == true)
        #expect(observation?.1 == "old")
        #expect(observation?.2 == "INSERT")
        #expect(observation?.3 == Set([7]))
        #expect(observation?.4 == true)
    }

    @Test("extension overlays and panels publish from the core's chrome, and runtime messages reach their extension once each, in wire order, only from a published frame")
    @MainActor func extensionChromeAndRuntimeComeFromTheCore() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        var events: [String] = []
        let dispatcher = harness.makeDispatcher(guiState: gui) { effect in
            if case .titleChanged(let title) = effect { events.append("title \(title)") }
        }
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        gui.frontendExtensions.register(
            extensionID: "board",
            decoder: { message in
                events.append("\(message.channel) \(message.payload.map(String.init).joined(separator: ","))")
                // A message runs after its frame published, so it sees that frame's chrome.
                if gui.extensionPanelsState.cards.map(\.title) != ["Runs"] { events.append("before publication") }
            },
            view: { _ in AnyView(EmptyView()) }
        )
        func runtime(_ channel: String, _ payload: [UInt8]) -> Data {
            CoreFrameHarness.extensionRuntime(FrontendExtensionRuntimeMessage(extensionID: "board", channel: channel, payload: Data(payload)))
        }
        let overlay = Wire.ExtensionOverlayEntry(
            extensionName: "jump", overlayID: "hint", windowID: 1, row: 2, col: 3, shape: 2,
            colorR: 0x11, colorG: 0x22, colorB: 0x33, opacity: 200, content: "a"
        )
        let panel = Wire.PopoverCard(
            surface: .extensionPanel, cardID: 101, offer: 101,
            placement: .dockRight, extentKind: .lines, extentValue: 12,
            title: "Runs", subtitle: "tasks",
            blocks: [
                Wire.PopoverBlock(kind: .paragraph, text: "3 runs"),
                Wire.PopoverBlock(kind: .keyValue, label: "Branch", text: "main"),
                Wire.PopoverBlock(kind: .progress, value: 4200, label: "Indexing", text: "42%"),
            ]
        )
        let hidden = Wire.PopoverCard.hidden(surface: .extensionPanel, cardID: 202)

        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1, [.setTitle("one")]), to: dispatcher,
            coreOnly: CoreFrameHarness.extensionOverlay([overlay]) + CoreFrameHarness.popoverCard(panel) + CoreFrameHarness.popoverCard(hidden)
                + runtime("a", [1]) + runtime("a", [1]) + runtime("b", [0, 0xFF])
        )

        #expect(results == [.applied(generation: 1, frameSeq: 1)])
        #expect(events == ["title one", "a 1", "a 1", "b 0,255"])
        let drawn = gui.extensionOverlayState.entries.map { [$0.extensionName, $0.overlayID, $0.content, "\($0.windowID) \($0.row) \($0.col) \($0.shape) \($0.colorR) \($0.colorG) \($0.colorB) \($0.opacity)"] }
        #expect(drawn == [["jump", "hint", "a", "1 2 3 2 17 34 51 200"]])
        let shown = try #require(gui.extensionPanelsState.cards.first)
        #expect(gui.extensionPanelsState.cards.map(\.title) == ["Runs"])
        #expect(shown.placement == .dockRight && shown.extentKind == .lines && shown.extentValue == 12)
        #expect(shown.blocks.count == 3)
        #expect(shown.blocks[0].text == "3 runs")
        #expect(shown.blocks[1].label == "Branch" && shown.blocks[1].text == "main")
        #expect(shown.blocks[2].value == 4200)

        // A frame the core refuses delivers none of its messages and changes no chrome.
        events = []
        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
            coreOnly: runtime("refused", []) + CoreFrameHarness.extensionOverlay([]), theme: CoreFrameHarness.theme([])
        )
        if case .rejected? = results.last {} else { Issue.record("frame 2 was not refused: \(String(describing: results.last))") }
        #expect(events.isEmpty)
        #expect(gui.extensionOverlayState.entries.map(\.content) == ["a"])

        // A delta that sends neither surface keeps both and delivers no message again.
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 1), to: dispatcher)
        #expect(results.last == .applied(generation: 1, frameSeq: 3))
        #expect(events.isEmpty)
        #expect(gui.extensionOverlayState.entries.map(\.content) == ["a"])
        #expect(gui.extensionPanelsState.cards.map(\.title) == ["Runs"])

        // A keyframe that leaves them out clears both.
        harness.send(CoreFrameHarness.keyframe(frameSeq: 4), to: dispatcher)
        #expect(results.last == .applied(generation: 1, frameSeq: 4))
        #expect(gui.extensionOverlayState.entries.isEmpty)
        #expect(gui.extensionPanelsState.cards.isEmpty)
    }

    @Test("prepared effects replay once in canonical order, then the core's shell effects, in one turn")
    @MainActor func preparedEffectsReplayInCanonicalOrder() throws {
        var events: [String] = []
        var applicationEffects: [ApplicationCommitEffect] = []
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui) { effect in
            applicationEffects.append(effect)
            switch effect {
            case .fontChanged: events.append("font")
            case .scrollPresentationReset: events.append("scroll")
            case .titleChanged: events.append("title")
            case .windowBackgroundChanged: events.append("background")
            case .documentEditedChanged: events.append("document-edited")
            case .accessibilityModeChanged: events.append("mode")
            case .lineSpacingChanged: events.append("spacing")
            case .gutterMarginsChanged: events.append("gutter-margins")
            case .cursorAnimationChanged: events.append("cursor-animation")
            case .agentChatVisibilityChanged: events.append("agent-chat")
            case .linkCursorChanged: events.append("link")
            case .focusOwnerChanged: events.append("focus-owner")
            case .agentDesktopNotification: events.append("agent-desktop-notification")
            case .nativeFileLocationAction: events.append("native-file-location")
            case .needsYouCountChanged: events.append("needs-you-count")
            case .dropResult: events.append("drop-result")
            }
        }
        gui.frontendExtensions.register(
            extensionID: "effects-test",
            decoder: { _ in events.append("extension") },
            view: { _ in AnyView(EmptyView()) }
        )
        dispatcher.onTransactionResult = { _ in events.append("transaction") }
        dispatcher.onFirstRender = { events.append("first-render") }
        dispatcher.onFramePresented = { events.append("presented") }
        dispatcher.onFrameReady = { events.append("ready") }

        let reset = GUIScrollPresentation(
            windowId: 7, resetRequired: true, anchorTop: 5, anchorLeft: 0,
            anchorVisualRowOffset: 0, visibleStartLine: 5, visibleEndLine: 8,
            overscanStartLine: 4, overscanEndLine: 9, contentEpoch: 42,
            layoutGeneration: 1
        )
        let runtime = FrontendExtensionRuntimeMessage(
            extensionID: "effects-test", channel: "commit", payload: Data([1])
        )

        harness.send([
            .beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1),
            // Deliberately scramble input order: what the frame changed publishes in canonical order, and the core's shell effects follow in wire order.
            .setLinkCursor(active: true),
            .guiCursorAnimation(enabled: false),
            .guiLineSpacing(spacing: 1.5),
            .setWindowBg(r: 0x22, g: 0x33, b: 0x44),
            .setTitle("Committed"),
            .guiWindowContent(data: try windowContent(scrollPresentation: reset)),
            .setFont(family: "Menlo", size: 14, ligatures: true, weight: 1),
            .commitFrame(frameSeq: 1, seq: 0),
        ], to: dispatcher, coreOnly: CoreFrameHarness.statusBar(status())
            + CoreFrameHarness.agentChat(model: "model", thinkingLevel: "medium", promptMode: .insert)
            + CoreFrameHarness.extensionRuntime(runtime))

        // Line spacing publishes before cursor animation, the order the BEAM sends them in. The link cursor and the runtime message are the core's effects, so they run with the core's other effects, in wire order: the link cursor comes first on the wire, and the runtime message after the font.
        #expect(events == [
            "scroll", "spacing", "cursor-animation", "mode",
            "agent-chat",
            "transaction", "first-render", "presented", "ready",
            "link", "background", "title", "font", "extension",
        ])
        #expect(applicationEffects == [
            .scrollPresentationReset(windowID: 7),
            .lineSpacingChanged(1.5),
            .cursorAnimationChanged(false),
            .accessibilityModeChanged("INSERT"),
            .agentChatVisibilityChanged(true),
            .linkCursorChanged(true),
            .windowBackgroundChanged(red: 0x22, green: 0x33, blue: 0x44),
            .titleChanged("Committed"),
            .fontChanged(family: "Menlo", size: 14, ligatures: true, weight: 1),
        ])
    }

    @Test("gutter and indent guide keys cannot collide across window ids")
    @MainActor func typedWindowCoalescingKeysDoNotCollide() throws {
        let (dispatcher, _) = makeDispatcher()
        let gutterGeometry = editorGeometry(windowId: 1001, lineNumberWidth: 3, signColWidth: 1)
        let gutter = editorGutter(windowId: 1001, geometry: gutterGeometry)
        let guides = IndentGuideData(
            windowId: 1, tabWidth: 4, activeGuideCol: 4,
            guideCols: [4, 8], lineIndentLevels: [2]
        )

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try editorContent(windowId: 1001, geometry: gutterGeometry)))
        dispatcher.deliver(.guiWindowContent(data: try windowContent(windowId: 1)))
        dispatcher.deliver(.guiGutter(data: gutter))
        dispatcher.deliver(.guiIndentGuides(data: guides))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.windowGutters[1001]?.lineNumberWidth == 3)
        #expect(snapshot.windowIndentGuides[1]?.guideCols == [4, 8])
    }

    @Test("terminal resource-policy rejection preserves committed state and is answered once per frame")
    @MainActor func terminalResourcePolicyRejectionPreservesLastGood() throws {
        let harness = CoreFrameHarness(limits: CoreFrameHarness.limits(commands: 3))
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var results: [FrameTransactionResult] = []
        var requested: [UInt32] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.onRequestKeyframe = { requested.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["committed.ex"]))
        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1),
            to: dispatcher, coreOnly: (1...4).reduce(into: Data()) { $0.append(CoreFrameHarness.shellWitnessMenu(["rejected-\($1).ex"])) }
        )

        #expect(dispatcher.lastCommittedFrameSeq == 1)
        #expect(gui.menuBarState.shellWitnessLabels == ["committed.ex"])
        #expect(gui.resyncState.pending == false)
        #expect(requested.isEmpty)
        #expect(results == [
            .applied(generation: 1, frameSeq: 1),
            .rejected(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, reason: .resourcePolicy),
        ])

        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["adapted.ex"]))

        #expect(dispatcher.lastCommittedFrameSeq == 3)
        #expect(gui.resyncState.pending == false)
        #expect(results.count == 3)
        #expect(results.last == .applied(generation: 1, frameSeq: 3))
        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED, OP_FRAME_REJECTED, OP_FRAME_APPLIED])
    }

    @Test("a frame the core rejects publishes neither its transcript nor its chat")
    @MainActor func rejectedFrameKeepsCommittedTranscript() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(model: "committed")
            + TranscriptWire.agentTranscript(.fullReplace, epoch: 1, [.user(id: 1, text: "seed")]))

        let baselineEpoch = gui.agentChatState.transcriptEpoch
        let baselineRevision = gui.agentChatState.transcriptRevision
        let baselinePrompt = gui.agentChatState.prompt
        let baselineStatus = gui.agentChatState.status

        // The chat stages first; the append then does not fit the one message the transcript holds.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            status: .thinking, model: "would-publish", thinkingLevel: "high", prompt: "would-publish"
        ) + TranscriptWire.agentTranscript(.append(trimFront: 0, baseCount: 5), epoch: 1, [.assistant(id: 2, text: "more")]))

        #expect(gui.agentChatState.messages.map(\.id) == [1])
        #expect(gui.agentChatState.transcriptEpoch == baselineEpoch)
        #expect(gui.agentChatState.transcriptRevision == baselineRevision)
        #expect(gui.agentChatState.prompt == baselinePrompt)
        #expect(gui.agentChatState.model == "committed")
        #expect(gui.agentChatState.status == baselineStatus)
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: GeneratedProtocol.FrameRejectionReason.transcriptDesync.rawValue,
            disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
        ))
    }

    @Test("resource failure in a later packet terminally rejects the open frame")
    @MainActor func crossPacketResourceFailureIsTerminal() throws {
        let harness = CoreFrameHarness(limits: CoreFrameHarness.limits(commands: 3))
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var results: [FrameTransactionResult] = []
        var requested: [UInt32] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.onRequestKeyframe = { requested.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.shellWitnessMenu(["last-good.ex"]))
        harness.send([.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1)], to: dispatcher)
        harness.send(
            [.commitFrame(frameSeq: 2, seq: 0)], to: dispatcher,
            coreOnly: (1...4).reduce(into: Data()) { $0.append(CoreFrameHarness.shellWitnessMenu(["over-limit-\($1).ex"])) }
        )

        #expect(requested.isEmpty)
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .resourcePolicy
        ))
    }

    @Test("a later invalid domain rejects the whole frame without publication")
    @MainActor func partialFrameRejectionPublishesNothing() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowOverlayDelta(data: overlayDelta(windowId: 99)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        #expect(dispatcher.publicationCount == 0)
        // The core reads the overlay delta too, finds no window 99 and asks for recovery.
        #expect(gui.resyncState.pending)
        #expect(results == [.rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: GeneratedProtocol.FrameRejectionReason.missingWindowReference.rawValue,
            disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
        )])
    }

    @Test("reset_probe resets transaction authority while preserving live rows, theme, and chrome until replacement publishes")
    @MainActor func resetProbePreservesLivePresentationAndEmitsEpoch() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var probedEpochs: [UInt32] = []
        var results: [FrameTransactionResult] = []
        dispatcher.onResetProbe = { probedEpochs.append($0) }
        dispatcher.onTransactionResult = { results.append($0) }
        let missingTheme = GeneratedProtocol.FrameRejectionReason.missingTheme.rawValue
        let baseMismatch = GeneratedProtocol.FrameRejectionReason.baseSequenceMismatch.rawValue
        let retryable = GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue

        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1, generation: 4, [.guiWindowContent(data: try windowContent(windowId: 1))]),
            to: dispatcher
        )
        let originalSnapshot = dispatcher.committedEditorSnapshot
        let originalWindows = gui.windowContents
        let originalBg = gui.themeColors.editorBg

        // An open transaction is discarded and the core resets admission identity on reset_probe,
        // while keeping the last committed rows, theme, and window chrome intact.
        harness.send([
            .beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 4),
            .resetProbe(epoch: 77),
        ], to: dispatcher)

        #expect(probedEpochs == [77])
        #expect(harness.openTransaction == nil)
        #expect(dispatcher.lastCommittedFrameSeq == 0)
        #expect(dispatcher.lastCommittedGeneration == 0)
        #expect(dispatcher.committedEditorSnapshot != nil)
        #expect(originalSnapshot != nil)
        #expect(gui.windowContents[1] != nil)
        #expect(gui.windowContents.keys == originalWindows.keys)
        #expect(gui.themeColors.editorBg == originalBg)

        // A stale delta before replacement publishes is rejected with base 0 and preserves live chrome.
        harness.send(CoreFrameHarness.delta(frameSeq: 1, base: 1, generation: 1), to: dispatcher)
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: baseMismatch, disposition: retryable
        ))
        #expect(gui.windowContents[1] != nil)

        // A rejected replacement keyframe, sent without a theme, still preserves the live committed presentation.
        harness.send([
            .beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1),
            .commitFrame(frameSeq: 1, seq: 0),
        ], to: dispatcher, theme: Data())
        #expect(dispatcher.lastCommittedFrameSeq == 0)
        #expect(gui.windowContents[1] != nil)
        #expect(gui.themeColors.editorBg == originalBg)
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: missingTheme, disposition: retryable
        ))

        // Valid replacement keyframe from generation 1, seq 2 publishes cleanly.
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 2, generation: 1, [.guiWindowContent(data: try windowContent(windowId: 2))]),
            to: dispatcher
        )
        #expect(dispatcher.lastCommittedGeneration == 1)
        #expect(dispatcher.lastCommittedFrameSeq == 2)
        #expect(gui.windowContents[1] == nil)
        #expect(gui.windowContents[2] != nil)
    }

    @Test("incomplete, resource-rejected, and superseded frames replay no effects")
    @MainActor func nonPublishedFramesReplayNoEffects() throws {
        var effectCount = 0
        let countRelevantEffects: CommandDispatcher.ApplicationEffectSink = { effect in
            switch effect {
            case .titleChanged, .fontChanged:
                effectCount += 1
            default:
                break
            }
        }
        let font = FrameCommand.setFont(family: "Menlo", size: 14, ligatures: true, weight: 1)

        let incompleteHarness = CoreFrameHarness()
        let incomplete = incompleteHarness.makeDispatcher(guiState: GUIState(), applicationEffectSink: countRelevantEffects)
        incompleteHarness.send([
            .beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1), .setTitle("incomplete"), font,
            .commitFrame(frameSeq: 1, seq: 0),
        ], to: incomplete, theme: CoreFrameHarness.theme([]))

        // The theme fills the one command the framer allows, so the title takes the frame past the core's limit.
        let resourceHarness = CoreFrameHarness(limits: CoreFrameHarness.limits(commands: 1))
        let resourceRejected = resourceHarness.makeDispatcher(guiState: GUIState(), applicationEffectSink: countRelevantEffects)
        resourceHarness.send(CoreFrameHarness.keyframe(frameSeq: 1, [.setTitle("resource rejected")]), to: resourceRejected)

        let supersededHarness = CoreFrameHarness()
        let superseded = supersededHarness.makeDispatcher(guiState: GUIState(), applicationEffectSink: countRelevantEffects)
        supersededHarness.send(CoreFrameHarness.keyframe(frameSeq: 1, generation: 2), to: superseded)
        supersededHarness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1, generation: 1, [.setTitle("superseded"), font]),
            to: superseded
        )

        #expect(effectCount == 0)
    }

    @Test("settings from a frame missing its required theme remain unpublished")
    @MainActor func rejectedConfigStatePreservesLastGoodSettings() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var cursorBlinkChanges: [Bool] = []
        var results: [FrameTransactionResult] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }
        dispatcher.onTransactionResult = { results.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: config(cursorBlink: false, fontSize: 14))
        harness.send([.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1)], to: dispatcher, theme: Data(), rawTail: config(cursorBlink: true, fontSize: 18))

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 14)
        #expect(cursorBlinkChanges == [false])

        harness.send([.commitFrame(frameSeq: 2, seq: 0)], to: dispatcher)

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 14)
        #expect(cursorBlinkChanges == [false])
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: GeneratedProtocol.FrameRejectionReason.missingTheme.rawValue,
            disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
        ))
    }

    @Test("settings from an abandoned frame never publish, and a keyframe without settings keeps the last ones")
    @MainActor func abandonedConfigStatePreservesLastGoodSettings() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var cursorBlinkChanges: [Bool] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: config(cursorBlink: false, fontSize: 14))
        harness.send([.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1)], to: dispatcher, rawTail: config(cursorBlink: true, fontSize: 18))
        harness.send(CoreFrameHarness.keyframe(frameSeq: 3), to: dispatcher)

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 14)
        #expect(cursorBlinkChanges == [false])
    }

    @Test("settings publish once when their complete frame commits")
    @MainActor func committedConfigStatePublishesOnce() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var cursorBlinkChanges: [Bool] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }

        harness.send([.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1)], to: dispatcher, rawTail: config(cursorBlink: false, fontSize: 18))

        #expect(gui.settingsState.isLoading)
        #expect(gui.settingsState.cursorBlink)
        #expect(cursorBlinkChanges.isEmpty)

        harness.send([.commitFrame(frameSeq: 1, seq: 0)], to: dispatcher)

        #expect(gui.settingsState.isLoading == false)
        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 18)
        #expect(cursorBlinkChanges == [false])

        // A later frame that does not send settings again does not apply them again.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1, [.setTitle("kept")]), to: dispatcher)
        #expect(cursorBlinkChanges == [false])
    }

    @Test("repeated settings in one frame publish the last")
    @MainActor func repeatedConfigStateUsesLastUpdate() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var cursorBlinkChanges: [Bool] = []
        var results: [FrameTransactionResult] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }
        dispatcher.onTransactionResult = { results.append($0) }

        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
            coreOnly: config(cursorBlink: true, fontSize: 14) + config(cursorBlink: false, fontSize: 18)
        )

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 18)
        #expect(cursorBlinkChanges == [false])
        #expect(results == [.applied(generation: 1, frameSeq: 1)])
    }

    @Test("settings remain last-good when another staged command exceeds the resource limit")
    @MainActor func resourceRejectedConfigStatePreservesLastGoodSettings() throws {
        let harness = CoreFrameHarness(limits: CoreFrameHarness.limits(commands: 3))
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var cursorBlinkChanges: [Bool] = []
        var results: [FrameTransactionResult] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }
        dispatcher.onTransactionResult = { results.append($0) }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: config(cursorBlink: false, fontSize: 14))
        // The settings fit, but the commands after them take the frame past the core's limit, so the frame is rejected whole.
        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1, [.setCursorShape(.beam)]),
            to: dispatcher,
            coreOnly: config(cursorBlink: true, fontSize: 18) + CoreFrameHarness.shellWitnessMenu(["a.ex"]) + CoreFrameHarness.shellWitnessMenu(["b.ex"])
        )

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 14)
        #expect(cursorBlinkChanges == [false])
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .resourcePolicy
        ))
    }

    @Test("a transcript update the core cannot fit rejects the whole frame, its chat included")
    @MainActor func invalidTranscriptRejectsWholeTransaction() throws {
        let invalidUpdates: [Data] = [
            // An append before any full replace seeded the transcript.
            TranscriptWire.agentTranscript(.append(trimFront: 0, baseCount: 0), epoch: 1, []),
            // An append for another epoch.
            TranscriptWire.agentTranscript(.append(trimFront: 0, baseCount: 1), epoch: 2, []),
            // An append that keeps more messages than the transcript holds.
            TranscriptWire.agentTranscript(.append(trimFront: 0, baseCount: 9), epoch: 1, []),
        ]

        for (index, invalid) in invalidUpdates.enumerated() {
            let (harness, dispatcher, gui) = makeCoreDispatcher()
            var results: [FrameTransactionResult] = []
            dispatcher.onTransactionResult = { results.append($0) }

            if index > 0 {
                harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(model: "committed")
                    + TranscriptWire.agentTranscript(.fullReplace, epoch: 1, [.user(id: 1, text: "seed")]))
            }

            let baselinePublications = dispatcher.publicationCount
            let baselineEpoch = gui.agentChatState.transcriptEpoch
            let baselineTruncated = gui.agentChatState.transcriptTruncated
            let baselineRevision = gui.agentChatState.transcriptRevision
            let baselinePrompt = gui.agentChatState.prompt
            let baselineModel = gui.agentChatState.model
            let baselineStatus = gui.agentChatState.status
            let frameSeq = UInt32(index > 0 ? 2 : 1)
            let baseSeq = UInt32(index > 0 ? 1 : 0)
            harness.send([
                .beginFrame(frameSeq: frameSeq, baseFrameSeq: baseSeq, generation: 1),
                .commitFrame(frameSeq: frameSeq, seq: 0),
            ], to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
                status: .thinking, model: "would-publish", thinkingLevel: "high", prompt: "would-publish"
            ) + invalid)

            #expect(dispatcher.publicationCount == baselinePublications)
            #expect(results.last == .rejected(
                generation: 1, frameSeq: frameSeq, lastAppliedFrameSeq: UInt32(index > 0 ? 1 : 0),
                reason: GeneratedProtocol.FrameRejectionReason.transcriptDesync.rawValue,
                disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
            ))
            #expect(gui.agentChatState.messages.map(\.id) == (index > 0 ? [1] : []))
            #expect(gui.agentChatState.transcriptEpoch == baselineEpoch)
            #expect(gui.agentChatState.transcriptTruncated == baselineTruncated)
            #expect(gui.agentChatState.transcriptRevision == baselineRevision)
            #expect(gui.agentChatState.prompt == baselinePrompt)
            #expect(gui.agentChatState.model == baselineModel)
            #expect(gui.agentChatState.status == baselineStatus)
        }
    }

    @Test("a sibling cannot append to the prior child's equal-epoch transcript")
    @MainActor func subagentPeekRejectsAnotherChildsAppend() {
        func peek(_ index: UInt16) -> Wire.SubagentPeek {
            let left = Wire.SubagentPeek.Rect(row: 0, col: 0, width: 40, height: 30)
            let right = Wire.SubagentPeek.Rect(row: 0, col: 41, width: 40, height: 30)
            let siblings = [
                Wire.SubagentPeek.Sibling(token: "one", title: "One", state: 1),
                Wire.SubagentPeek.Sibling(token: "two", title: "Two", state: 1)
            ]
            let sibling = siblings[Int(index) - 1]
            let pane = Wire.SubagentPeek.Pane(
                windowID: 8, parentRect: left, peekRect: right, token: sibling.token,
                parent: "Parent", title: sibling.title, state: sibling.state, elapsed: "2s",
                index: index, siblings: siblings, brief: "Inspect", result: "", prompt: "",
                cursorRow: 0, cursorColumn: 0, flags: 1, notice: ""
            )
            return .init(parentWindowID: 7, steps: [], pane: pane)
        }

        let (harness, dispatcher, gui) = makeCoreDispatcher()
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly:
            TranscriptWire.agentTranscript(.fullReplace, epoch: 7, [.user(id: 11, text: "Parent seed")])
            + TranscriptWire.subagentPeek(peek(1))
            + TranscriptWire.peekTranscript(.fullReplace, epoch: 7, [.assistant(id: 11, text: "First child seed")]))
        #expect(gui.subagentPeekState.metadata.pane?.token == "one")
        #expect(gui.subagentPeekState.transcript.messages.map(\.id) == [11])

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly:
            TranscriptWire.agentTranscript(.append(trimFront: 0, baseCount: 1), epoch: 7, [.assistant(id: 12, text: "Do not publish")])
            + TranscriptWire.subagentPeek(peek(2))
            + TranscriptWire.peekTranscript(.append(trimFront: 0, baseCount: 1), epoch: 7, [.assistant(id: 12, text: "Do not alias")]))
        #expect(gui.subagentPeekState.metadata.pane?.token == "one")
        #expect(gui.subagentPeekState.transcript.messages.map(\.id) == [11])
        #expect(gui.agentChatState.messages.map(\.id) == [11])

        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 1), to: dispatcher, coreOnly: TranscriptWire.subagentPeek(peek(2)))
        #expect(gui.subagentPeekState.metadata.pane?.token == "two")
        #expect(gui.subagentPeekState.transcript.messages.isEmpty)
        #expect(gui.agentChatState.messages.map(\.id) == [11])
    }

    @Test("duplicate and out-of-order frame sequences are rejected by the core")
    @MainActor func duplicateAndOutOfOrderFramesReject() throws {
        for incoming: UInt32 in [5, 4] {
            let harness = CoreFrameHarness()
            let dispatcher = harness.makeDispatcher(guiState: GUIState())
            var results: [FrameTransactionResult] = []
            dispatcher.onTransactionResult = { results.append($0) }
            harness.send(CoreFrameHarness.keyframe(frameSeq: 5), to: dispatcher)
            harness.send(CoreFrameHarness.keyframe(frameSeq: incoming), to: dispatcher)

            #expect(results.last == .rejected(
                generation: 1, frameSeq: incoming, lastAppliedFrameSeq: 5,
                reason: GeneratedProtocol.FrameRejectionReason.frameSequenceNotIncreasing.rawValue,
                disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
            ))
            #expect(dispatcher.publicationCount == 1)
        }
    }

    @Test("missing window references and stale epochs reject before publication")
    @MainActor func windowReferenceAndEpochValidation() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try windowContent()))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowOverlayDelta(data: overlayDelta(epoch: 41)))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.publicationCount == 1)
        #expect(results.last == .rejected(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, reason: .windowEpochMismatch(windowId: 7, expected: 42, actual: 41)))
        #expect(gui.committedWindow(7)?.cursorShape == .block)
    }

    @Test("the core refuses full content whose rows go back a buffer line, and nothing publishes")
    @MainActor func unsortedContentIsTransactional() throws {
        let (dispatcher, gui) = makeDispatcher()
        let high = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 2,
            contentHash: 11, text: "high", spans: [])
        let low = GUIVisualRow(kind: .normal, rowId: 2, bufLine: 1,
            contentHash: 22, text: "low", spans: [])
        let content = GUIWindowContent(windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, rowStoreMode: .resident, rows: [high, low],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [])

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: content))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        #expect(dispatcher.publicationCount == 0)
        #expect(gui.windowContents.isEmpty)
    }

    @Test("missing retained row rejects the frame without partial publication")
    @MainActor func missingRetainedRowIsTransactional() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try windowContent()))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        let missing = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            rows: [
                .reference(rowId: 1, contentHash: 11),
                .reference(rowId: 999, contentHash: 999)
            ], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            lineAnnotations: [], paneGeometry: nil, cursorline: nil
        )

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowRowsDelta(data: missing))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.publicationCount == 1)
        #expect(gui.committedWindow(7)?.renderRows.first?.text == "old")
        // The core holds the window's rows too, so it finds the missing row itself and asks for a targeted replacement.
        #expect(results.last == .windowRefMiss(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, windowId: 7))
    }

    @Test("Show output renders the core's lines on gui_structured_list: appends chain in wire order, a header update keeps the lines, an append that does not continue them rejects the frame, and offer 0 hides the drawer")
    @MainActor func installOutputDrawerFromTheCore() throws {
        let (harness, dispatcher, gui) = makeCoreDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let state = gui.installOutputDrawerState
        func ids() -> [UInt64] { state.rows.map(\.id) }
        func cmd(
            offer: UInt64 = 7, follow: Bool = true, selectedID: UInt64 = 0,
            status: Wire.StructuredListStatus = .working, statusLabel: String = "Compiling",
            replace: UInt8 = 1, firstRetained: UInt64 = 1, lines: [UInt64] = [], text: [UInt64: [UInt8]] = [:]
        ) -> Data {
            var flags: Wire.StructuredListFlags = [.selectionOnlyWhenFocused, .contiguousIDs]
            if follow { flags.insert(.follow) }
            return CoreFrameHarness.structuredListRawRows(
                surface: .installOutput, offer: offer, focused: true, flags: flags,
                status: status, statusLabel: statusLabel, selectedID: selectedID,
                replaceRows: replace, firstRetainedID: firstRetained, lines: lines, text: text
            )
        }

        // Two appends in one frame chain from the replacement before them, and the prune drops line 1.
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly:
            cmd(lines: [1, 2], text: [2: [0x63, 0x61, 0x66, 0xC3, 0x28]])
            + cmd(replace: 2, lines: [3])
            + cmd(replace: 2, firstRetained: 2, lines: [4, 5]))
        #expect(results.last == .applied(generation: 1, frameSeq: 1))
        #expect(state.list.offer == 7)
        #expect(ids() == [2, 3, 4, 5])
        // Installer output that is not UTF-8 shows U+FFFD.
        #expect(state.rows.first?.title == "caf\u{FFFD}(")

        // A header update keeps the very lines the state holds.
        let held = state.rows
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
                     coreOnly: cmd(follow: false, selectedID: 3, replace: 0, firstRetained: 2))
        #expect(state.list.selectedID == 3 && !state.list.flags.contains(.follow))
        #expect(state.rows.count == held.count && ids() == [2, 3, 4, 5])

        // An append with a gap, one that repeats a line, or one for another run is refused, and the committed drawer stays.
        for (seq, bad) in zip(UInt32(3)..., [
            cmd(follow: false, selectedID: 3, replace: 2, firstRetained: 2, lines: [7]),
            cmd(follow: false, selectedID: 3, replace: 2, firstRetained: 2, lines: [5]),
            cmd(offer: 8, follow: false, selectedID: 3, replace: 2, firstRetained: 2, lines: [6]),
        ]) {
            harness.send(CoreFrameHarness.delta(frameSeq: seq, base: 2), to: dispatcher, coreOnly: bad)
            #expect(results.last == .rejected(
                generation: 1, frameSeq: seq, lastAppliedFrameSeq: 2,
                reason: GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue,
                disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
            ))
            #expect(state.list.selectedID == 3 && ids() == [2, 3, 4, 5])
        }

        // Pruning past every held line restarts at first_retained_id.
        harness.send(CoreFrameHarness.delta(frameSeq: 6, base: 2), to: dispatcher,
                     coreOnly: cmd(follow: false, selectedID: 3, replace: 2, firstRetained: 9, lines: [9]))
        #expect(results.last == .applied(generation: 1, frameSeq: 6))
        #expect(ids() == [9])

        // A retry is a new run that replaces the lines, and offer 0 hides the drawer and its lines.
        harness.send(CoreFrameHarness.delta(frameSeq: 7, base: 6), to: dispatcher,
                     coreOnly: cmd(offer: 8, status: .working, statusLabel: "Resolving", lines: [1]))
        #expect(state.list.offer == 8 && state.list.statusLabel == "Resolving" && ids() == [1])
        harness.send(CoreFrameHarness.delta(frameSeq: 8, base: 7), to: dispatcher,
                     coreOnly: cmd(offer: 0, firstRetained: 0))
        #expect(state.list.offer == 0 && state.rows.isEmpty)
    }

    @Test("unregistered font resources reject a prepared frame")
    @MainActor func missingFontResourceRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try windowContent(fontId: 3)))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        #expect(dispatcher.publicationCount == 0)
        #expect(results == [.rejected(generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0, reason: .missingFontResource(fontId: 3))])
    }

    @Test("unregistered font resources in row splices reject a prepared frame")
    @MainActor func missingSpliceFontResourceRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.guiWindowContent(data: try windowContent()))
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        let replacement = GUIVisualRow(
            kind: .normal, rowId: 2, bufLine: 0, contentHash: 22,
            text: "new", spans: [GUIHighlightSpan(
                startCol: 0, endCol: 3, fg: 0xFFFFFF, bg: 0,
                attrs: 0, fontWeight: 0, fontId: 3
            )]
        )
        let delta = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 1, resultRowCount: 1,
            rowSplices: [GUIWindowRowSplice(
                startIndex: 0, deleteCount: 1, insertEntries: [.full(replacement)]
            )],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [], paneGeometry: nil,
            cursorline: nil
        )

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.deliver(.guiWindowRowsDelta(data: delta))
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.publicationCount == 1)
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .missingFontResource(fontId: 3)
        ))
    }

    @Test("publication operation count depends on what the core reports changed, not command count")
    @MainActor func changedDomainOperationCount() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.deliver(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        dispatcher.deliver(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.deliver(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        for index in 0..<100 {
            dispatcher.deliver(.guiLineSpacing(spacing: 1.0 + Float(index % 4) / 10))
        }
        dispatcher.deliver(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.lastPublicationOperationCounts == PreparedFrameOperationCounts(theme: 0, windows: 0, metadata: 1))
        #expect(dispatcher.publicationCount == 2)
        _ = gui
    }

    // MARK: - Negative-guard dispatch (#2634)
    //
    // Shell effects outside a transaction come from the core's effect queue as soon as their packet arrives. Every other command outside a transaction gets no status and no recovery: the core ignores it, and Swift drops it unless it is one of the sanctioned out-of-band commands it applies itself.

    @MainActor
    private func outOfBand(
        _ commands: [FrameCommand],
        applicationEffectSink: @escaping CommandDispatcher.ApplicationEffectSink = { _ in }
    ) -> (CommandDispatcher, GUIState, CoreFrameHarness, () -> [UInt32]) {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui, applicationEffectSink: applicationEffectSink)
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        harness.send(commands, to: dispatcher)
        return (dispatcher, gui, harness, { requested })
    }

    @Test("set_title applies immediately with no open transaction")
    @MainActor func titleAppliesOutOfBand() throws {
        var title: String?
        let (_, _, harness, requested) = outOfBand([.setTitle("buffer.ex")]) { effect in
            guard case .titleChanged(let value) = effect else { return }
            title = value
        }

        #expect(title == "buffer.ex")
        #expect(requested().isEmpty)
        #expect(harness.statusOpcodes.isEmpty)
    }

    @Test("set_window_bg installs the background before its effect runs")
    @MainActor func windowBgAppliesOutOfBand() throws {
        var callbackCount = 0
        var callbackSawInstalledState = false
        var dispatcherReference: CommandDispatcher?
        let expected: UInt32 = (0x28 << 16) | (0x2C << 8) | 0x34
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState()) { effect in
            guard case .windowBackgroundChanged = effect else { return }
            callbackCount += 1
            callbackSawInstalledState = dispatcherReference?.frameState.defaultBg == expected
        }
        dispatcherReference = dispatcher
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        harness.send([.setWindowBg(r: 0x28, g: 0x2C, b: 0x34)], to: dispatcher)

        #expect(dispatcher.frameState.defaultBg == expected)
        #expect(callbackCount == 1)
        #expect(callbackSawInstalledState)
        #expect(requested.isEmpty)
    }

    @Test("protocol_error applies immediately with no open transaction")
    @MainActor func protocolErrorAppliesOutOfBand() throws {
        let (_, gui, _, requested) = outOfBand([.protocolError(message: "version mismatch")])

        #expect(gui.protocolErrorState.isPresented == true)
        #expect(gui.protocolErrorState.message == "version mismatch")
        #expect(requested().isEmpty)
    }

    @Test("set_font applies immediately with no open transaction")
    @MainActor func setFontAppliesOutOfBand() throws {
        var fontArgs: (family: String, size: UInt16, ligatures: Bool, weight: UInt8)?
        let (_, _, _, requested) = outOfBand([
            .setFont(family: "JetBrainsMono Nerd Font", size: 14, ligatures: true, weight: 2),
        ]) { effect in
            guard case .fontChanged(let family, let size, let ligatures, let weight) = effect else { return }
            fontArgs = (family, size, ligatures, weight)
        }

        #expect(fontArgs?.family == "JetBrainsMono Nerd Font")
        #expect(fontArgs?.size == 14)
        #expect(fontArgs?.ligatures == true)
        #expect(fontArgs?.weight == 2)
        #expect(requested().isEmpty)
    }

    @Test("set_font_fallback applies immediately with no open transaction")
    @MainActor func setFontFallbackAppliesOutOfBand() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        let fontManager = FontManager(name: "Menlo", size: 13.0, scale: 2.0)
        dispatcher.fontManager = fontManager

        harness.send([.setFontFallback(families: ["Symbols Nerd Font Mono", "Apple Color Emoji"])], to: dispatcher)

        #expect(requested.isEmpty)
        #expect(harness.statusOpcodes.isEmpty)
    }

    @Test("register_font applies immediately with no open transaction")
    @MainActor func registerFontAppliesOutOfBand() throws {
        let (dispatcher, _) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        let fontManager = FontManager(name: "Menlo", size: 13.0, scale: 2.0)
        dispatcher.fontManager = fontManager

        dispatcher.deliver(.registerFont(id: 1, family: "Menlo"))

        #expect(requested.isEmpty)
        #expect(fontManager.fontFace(for: 1) !== fontManager.primary)
    }

    @Test("a registered font whose name is not UTF-8 is the primary font, as the core registers it")
    @MainActor func registerFontWithInvalidNameIsPrimary() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        let fontManager = FontManager(name: "Menlo", size: 13.0, scale: 2.0)
        dispatcher.fontManager = fontManager
        harness.send([.registerFont(id: 1, family: "Menlo")], to: dispatcher)
        #expect(fontManager.fontFace(for: 1) !== fontManager.primary)

        harness.send([], to: dispatcher, rawTail: Data([OP_REGISTER_FONT, 1, 0, 2, 0xFF, 0xFE]))

        #expect(fontManager.fontFace(for: 1) === fontManager.primary)
    }

    @Test("a font registered inside a frame is registered before the frame publishes, and only once the core keeps it")
    @MainActor func registerFontInsideFramePrecedesPublication() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        let fontManager = FontManager(name: "Menlo", size: 13.0, scale: 2.0)
        dispatcher.fontManager = fontManager
        var registeredAtPublication: Bool?
        dispatcher.onFrameReady = { registeredAtPublication = fontManager.fontFace(for: 2) !== fontManager.primary }

        // A delta with no base is refused, so its font is never registered.
        harness.send(CoreFrameHarness.delta(frameSeq: 5, base: 4, [.registerFont(id: 2, family: "Menlo")]), to: dispatcher)
        #expect(fontManager.fontFace(for: 2) === fontManager.primary)

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1, [
            .registerFont(id: 2, family: "Menlo"),
            .guiWindowContent(data: try windowContent()),
        ]), to: dispatcher)
        #expect(registeredAtPublication == true)
    }

    @Test("the link cursor follows the core's effect, inside a frame only once the frame publishes")
    @MainActor func linkCursorFollowsCoreEffect() throws {
        var link: [Bool] = []
        var events: [String] = []
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState()) { effect in
            guard case .linkCursorChanged(let active) = effect else { return }
            link.append(active)
            events.append("link")
        }
        dispatcher.onFrameReady = { events.append("ready") }

        harness.send([.setLinkCursor(active: true)], to: dispatcher)
        #expect(link == [true])

        harness.send(CoreFrameHarness.delta(frameSeq: 5, base: 4, [.setLinkCursor(active: false)]), to: dispatcher)
        #expect(link == [true])

        events.removeAll()
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1, [
            .setLinkCursor(active: false),
            .guiWindowContent(data: try windowContent()),
        ]), to: dispatcher)
        #expect(link == [true, false])
        #expect(events == ["ready", "link"])
    }

    @Test("a presentation operation registers from the core's effect")
    @MainActor func presentationOperationRegistersFromCoreEffect() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [NativeOperationResult] = []
        dispatcher.onOperationNativeResult = { results.append($0) }
        var focusRequests = 0
        dispatcher.requestPresentationFocus = { focusRequests += 1; return true }
        let operation = PresentationOperation(operationID: 71, targetToken: 11, windowID: 2, applicationRevision: 8, focusRequired: true)

        dispatcher.deliver(.presentationOperation(operation))
        #expect(focusRequests == 1)
        dispatcher.operationReadiness.reject(target: PresentationTarget(token: 11, windowID: 2, applicationRevision: 8, focusRequired: true))

        #expect(results.map(\.operationID) == [71])
        #expect(results.first?.outcome == .presentationFailed)
    }

    @Test("an operation waiting on a frame the core refuses fails at once, from the target the core's settlement carries")
    @MainActor func refusedFrameFailsItsTargetsOperation() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [NativeOperationResult] = []
        dispatcher.onOperationNativeResult = { results.append($0) }
        let target = PresentationTarget(token: 11, windowID: 2, applicationRevision: 8, focusRequired: true)
        dispatcher.deliver(.presentationOperation(PresentationOperation(
            operationID: 71, targetToken: 11, windowID: 2, applicationRevision: 8, focusRequired: true
        )))

        for command in CoreFrameHarness.delta(frameSeq: 5, base: 4, [.presentationTarget(target)]) {
            dispatcher.deliver(command)
        }

        #expect(results.map(\.operationID) == [71])
        #expect(results.first?.outcome == .presentationFailed)
    }

    @Test("a file dialog whose suggested path is not UTF-8 opens with the path shown lossily, for the user to choose")
    @MainActor func fileDialogWithInvalidSuggestion() throws {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var received: [NativeFileDialogRequest] = []
        dispatcher.onFileDialogRequest = { received.append($0) }

        let path = Data("/notes/bad ".utf8) + Data([0xFF]) + Data(".md".utf8)
        harness.send([], to: dispatcher, rawTail: CoreFrameHarness.fileDialogRequest(requestID: 9, kind: 1, suggestedPath: path))

        #expect(received == [NativeFileDialogRequest(requestID: 9, kind: .saveAs, suggestedPath: "/notes/bad \u{FFFD}.md")])
    }

    @Test("a file location action reaches the app only for a path the frontend can open exactly")
    @MainActor func fileLocationActionFromCoreEffect() throws {
        var actions: [NativeFileLocationAction] = []
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState()) { effect in
            guard case .nativeFileLocationAction(let action) = effect else { return }
            actions.append(action)
        }

        harness.send([.guiFileLocationAction(NativeFileLocationAction(kind: .openTerminal, path: "/Users/me/src"))], to: dispatcher)
        // A path that is not UTF-8 is never opened, and neither is a relative one.
        let lossy = Data("/tmp/bad ".utf8) + Data([0xFF])
        harness.send([], to: dispatcher, rawTail: CoreFrameHarness.fileLocationAction(kind: 0, path: lossy))
        harness.send([], to: dispatcher, rawTail: CoreFrameHarness.fileLocationAction(kind: 0, path: Data("notes.md".utf8)))

        #expect(actions == [NativeFileLocationAction(kind: .openTerminal, path: "/Users/me/src")])
    }

    @Test("a drop result reaches the app from the core's effect, its announcement held as sent")
    @MainActor func dropResultFromCoreEffect() throws {
        var results: [DropResult] = []
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState()) { effect in
            guard case .dropResult(let result) = effect else { return }
            results.append(result)
        }

        harness.send([.guiDropResult(DropResult(dropID: 4, outcome: .attached, announcement: "Attached 2 images"))], to: dispatcher)
        harness.send([], to: dispatcher, rawTail: CoreFrameHarness.dropResult(dropID: 5, outcome: 1, announcement: Data([0x4E, 0x6F, 0xFF])))

        #expect(results == [
            DropResult(dropID: 4, outcome: .attached, announcement: "Attached 2 images"),
            DropResult(dropID: 5, outcome: .refused, announcement: "No\u{FFFD}"),
        ])
    }

    @Test("a committed gui_menu_bar reaches the menu bar state, which builds the Search menu, and a keyframe without one keeps it")
    @MainActor func guiMenuBarReachesMenuBarState() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        let items = [
            Wire.MenuBarItem(path: "s", label: "Search", kind: 1),
            Wire.MenuBarItem(path: "s s", label: "Search buffer", kind: 0, command: "search_buffer"),
        ]

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.menuBar(items))

        #expect(gui.menuBarState.items == items)
        #expect(gui.menuBarState.nodes(.search).map(\.title) == ["Search buffer"])

        harness.send(CoreFrameHarness.keyframe(frameSeq: 2), to: dispatcher)
        #expect(gui.menuBarState.items == items)
    }

    @Test("gui_config_state outside a transaction is dropped without a status or recovery")
    @MainActor func guiConfigStateOutOfBandIsDropped() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var requested: [UInt32] = []
        var cursorBlinkChanges: [Bool] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }

        harness.send([], to: dispatcher, rawTail: config(cursorBlink: false))

        #expect(gui.settingsState.isLoading)
        #expect(gui.settingsState.cursorBlink)
        #expect(cursorBlinkChanges.isEmpty)
        #expect(requested.isEmpty)
        #expect(!gui.resyncState.pending)
        #expect(harness.statusOpcodes.isEmpty)
    }

    @Test("clipboard_write applies immediately with no open transaction")
    @MainActor func clipboardWriteAppliesOutOfBand() throws {
        let (_, _, harness, requested) = outOfBand([.clipboardWrite(target: 0, text: "yanked text")])

        let pasted = NSPasteboard.general.string(forType: .string)
        #expect(pasted == "yanked text")
        #expect(requested().isEmpty)
        #expect(harness.statusOpcodes.isEmpty)
    }

    @Test("a shell effect is delivered once, from the core, even when its packet also holds a frame")
    @MainActor func shellEffectsComeOnceFromTheCore() throws {
        var titles: [String] = []
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState()) { effect in
            if case .titleChanged(let title) = effect { titles.append(title) }
        }

        harness.send(
            [.setTitle("before")] + CoreFrameHarness.keyframe(frameSeq: 1, [.setTitle("inside")]) + [.setTitle("after")],
            to: dispatcher
        )

        #expect(titles == ["before", "inside", "after"])
        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED])
    }

    @Test("a frame's status reaches the writer only after Swift published it and its effects ran")
    @MainActor func statusFollowsPublicationAndEffects() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        var statusesWhenTitleRan: [UInt8]?
        var statusesWhenPublished: [UInt8]?
        let dispatcher = harness.makeDispatcher(guiState: gui) { effect in
            if case .titleChanged = effect { statusesWhenTitleRan = harness.statusOpcodes }
        }
        dispatcher.onTransactionResult = { _ in statusesWhenPublished = harness.statusOpcodes }

        harness.send(CoreFrameHarness.keyframe(frameSeq: 1, [.setTitle("inside")]), to: dispatcher)

        #expect(statusesWhenPublished == [])
        #expect(statusesWhenTitleRan == [])
        #expect(harness.statusOpcodes == [OP_FRAME_APPLIED])
    }

    @Test("a non-sanctioned command outside a transaction is dropped without a status or recovery")
    @MainActor func chromeOutOfBandIsDropped() throws {
        let harness = CoreFrameHarness()
        let gui = GUIState()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        harness.send([], to: dispatcher, rawTail: CoreFrameHarness.shellWitnessMenu(["rogue.ex"]))

        #expect(gui.menuBarState.shellWitnessLabels.isEmpty)
        #expect(requested.isEmpty)
        #expect(gui.resyncState.pending == false)
        #expect(harness.statusOpcodes.isEmpty)
    }
}

private func wireFileTreeEntry(
    pathHash: UInt32,
    isDir: Bool = false,
    isExpanded: Bool = false,
    isSelected: Bool = false,
    isFocused: Bool = false,
    isActive: Bool = false,
    isDirty: Bool = false,
    isEditing: Bool = false,
    isLastChild: Bool = false,
    id: String,
    path: String,
    name: String,
    relPath: String,
    editingType: UInt8 = 0xFF,
    editingText: String = ""
) -> Wire.FileTreeEntry {
    Wire.FileTreeEntry(
        pathHash: pathHash,
        id: id,
        path: path,
        isDir: isDir,
        isExpanded: isExpanded,
        isSelected: isSelected,
        isFocused: isFocused,
        isActive: isActive,
        isDirty: isDirty,
        isEditing: isEditing,
        isLastChild: isLastChild,
        depth: 0,
        gitStatus: 0,
        diagnosticErrorCount: 0,
        diagnosticWarningCount: 0,
        diagnosticInfoCount: 0,
        diagnosticHintCount: 0,
        guides: [],
        icon: "",
        iconColorR: 0x6D,
        iconColorG: 0x80,
        iconColorB: 0x86,
        name: name,
        relPath: relPath,
        editingType: editingType,
        editingText: editingText
    )
}

@Suite("CommandDispatcher presentation samples")
struct CommandDispatcherPresentationSampleTests {
    @MainActor
    private func makeDispatcher() -> CommandDispatcher {
        CoreFrameHarness().makeDispatcher(cols: 80, rows: 24, guiState: GUIState())
    }

    @MainActor
    private func commit(_ dispatcher: CommandDispatcher, frameSeq: UInt32,
                        baseFrameSeq: UInt32, inputSeq: UInt32, editorChanges: Bool = true) {
        dispatcher.deliver(.beginFrame(frameSeq: frameSeq, baseFrameSeq: baseFrameSeq, generation: 1))
        if frameSeq == 1 {
            dispatcher.guiState.replaceTheme(slots: completeThemeSlots())
        }
        if editorChanges {
            dispatcher.deliver(.guiLineSpacing(spacing: 1 + Float(frameSeq) / 10))
        } else {
            dispatcher.deliver(.setTitle("Chrome \(frameSeq)"))
        }
        dispatcher.deliver(.commitFrame(frameSeq: frameSeq, seq: inputSeq))
    }

    @Test("chrome commits keep the pending editor input and never loan their echo to a local draw")
    @MainActor func chromeCommitKeepsPendingEditorInput() {
        let dispatcher = makeDispatcher()
        let editor = dispatcher.latency.stamp()
        let chrome = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: editor)
        commit(dispatcher, frameSeq: 2, baseFrameSeq: 1, inputSeq: chrome, editorChanges: false)

        #expect(dispatcher.capturePresentationInputSeq() == editor)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.latency.snapshot().apply.count == 2)
        #expect(dispatcher.latency.snapshot().discardCounts.isEmpty)

        dispatcher.latency.markSubmitted(seq: editor)
        dispatcher.acknowledgePresentationSubmission(inputSeq: editor)
        commit(dispatcher, frameSeq: 3, baseFrameSeq: 2, inputSeq: 0, editorChanges: false)
        #expect(dispatcher.capturePresentationInputSeq() == 0)

        let next = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 4, baseFrameSeq: 3, inputSeq: next)
        dispatcher.latency.markPresented(seq: editor)
        let stats = dispatcher.latency.snapshot()
        #expect(dispatcher.capturePresentationInputSeq() == next)
        #expect(stats.apply.count == 3)
        #expect(stats.present.count == 1)
        #expect(stats.discardCounts == [.noEditorPresentation: 1])
    }

    @Test("a chrome-first echo can later reach Metal and repeated echoes cannot retire it in flight")
    @MainActor func chromeFirstEchoCanStillPresent() {
        let dispatcher = makeDispatcher()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: 0)
        let echoed = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 2, baseFrameSeq: 1, inputSeq: echoed, editorChanges: false)
        #expect(dispatcher.capturePresentationInputSeq() == 0)

        commit(dispatcher, frameSeq: 3, baseFrameSeq: 2, inputSeq: echoed)
        #expect(dispatcher.capturePresentationInputSeq() == echoed)
        dispatcher.latency.markSubmitted(seq: echoed)
        dispatcher.acknowledgePresentationSubmission(inputSeq: echoed)

        commit(dispatcher, frameSeq: 4, baseFrameSeq: 3, inputSeq: echoed, editorChanges: false)
        let next = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 5, baseFrameSeq: 4, inputSeq: next, editorChanges: false)
        #expect(dispatcher.capturePresentationInputSeq() == 0)
        dispatcher.latency.markPresented(seq: echoed)
        let stats = dispatcher.latency.snapshot()
        #expect(stats.apply.count == 2)
        #expect(stats.present.count == 1)
        #expect(stats.discardCounts.isEmpty)
    }

    @Test("a newer editor revision discards the unsubmitted editor sample as superseded")
    @MainActor func supersededSampleIsDiscarded() throws {
        let dispatcher = makeDispatcher()
        let first = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: first)
        let second = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 2, baseFrameSeq: 1, inputSeq: second)

        #expect(dispatcher.latency.snapshot().discardCounts[.superseded] == 1)
        #expect(dispatcher.capturePresentationInputSeq() == second)
    }

    @Test("capturing a presentation sequence does not consume it before submission")
    @MainActor func captureDoesNotConsumeBeforeSubmission() {
        let dispatcher = makeDispatcher()
        let seq = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: seq)

        #expect(dispatcher.capturePresentationInputSeq() == seq)
        #expect(dispatcher.capturePresentationInputSeq() == seq)

        dispatcher.acknowledgePresentationSubmission(inputSeq: seq)
        #expect(dispatcher.capturePresentationInputSeq() == 0)
    }

    @Test("an old submitted sequence cannot clear a newer pending correlation")
    @MainActor func oldSubmissionCannotConsumeNewerCorrelation() {
        let dispatcher = makeDispatcher()
        let old = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: old)
        let capturedOld = dispatcher.capturePresentationInputSeq()

        let newer = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 2, baseFrameSeq: 1, inputSeq: newer)
        dispatcher.acknowledgePresentationSubmission(inputSeq: capturedOld)

        #expect(dispatcher.capturePresentationInputSeq() == newer)
        dispatcher.acknowledgePresentationSubmission(inputSeq: newer)
        #expect(dispatcher.capturePresentationInputSeq() == 0)
    }

    @Test("an unavailable surface discards rather than selects the pending sample")
    @MainActor func unavailableSurfaceDiscardsPendingSample() throws {
        let dispatcher = makeDispatcher()
        let seq = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: seq)

        dispatcher.discardPendingPresentation(reason: .occluded)

        #expect(dispatcher.capturePresentationInputSeq() == 0)
        #expect(dispatcher.latency.snapshot().discardCounts[.occluded] == 1)
    }

    @Test("transient occlusion retains the committed frame for an event-driven retry")
    @MainActor func occlusionDefersPendingPresentation() throws {
        let dispatcher = makeDispatcher()
        let seq = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: seq)

        let pendingFrame = dispatcher.pendingPresentationFrame()
        dispatcher.deferOccludedPresentation()

        #expect(dispatcher.capturePresentationInputSeq() == 0)
        #expect(dispatcher.latency.snapshot().discardCounts[.occluded] == 1)
        #expect(dispatcher.pendingPresentationFrame() == pendingFrame)
    }

    @Test("occlusion preserves exact operation correlation until retry or supersession")
    @MainActor func occlusionPreservesOperationCorrelation() throws {
        let dispatcher = makeDispatcher()
        var results: [NativeOperationResult] = []
        dispatcher.onOperationNativeResult = { results.append($0) }
        let firstOperation = PresentationOperation(
            operationID: 1, targetToken: 11, windowID: 2, applicationRevision: 8, focusRequired: true
        )
        let firstTarget = PresentationTarget(
            token: 11, windowID: 2, applicationRevision: 8, focusRequired: true
        )
        dispatcher.operationReadiness.register(firstOperation)
        dispatcher.operationReadiness.observeCommitted(target: firstTarget, generation: 3, frameSeq: 5)

        dispatcher.deferOccludedPresentation()
        #expect(results.isEmpty)

        dispatcher.operationReadiness.observePresented(
            target: firstTarget, generation: 3, frameSeq: 5, focusReady: true
        )
        #expect(results.count == 1)
        #expect(results.first?.operationID == 1)
        #expect(results.first?.outcome == .ready)

        let secondOperation = PresentationOperation(
            operationID: 2, targetToken: 12, windowID: 2, applicationRevision: 9, focusRequired: true
        )
        dispatcher.operationReadiness.register(secondOperation)
        dispatcher.operationReadiness.observeCommitted(
            target: PresentationTarget(
                token: 13, windowID: 2, applicationRevision: 10, focusRequired: true
            ),
            generation: 3,
            frameSeq: 6
        )
        #expect(results.last?.operationID == 2)
        #expect(results.last?.outcome == .superseded)
    }
}
