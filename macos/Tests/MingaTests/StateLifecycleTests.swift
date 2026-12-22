/// Tests for GUI state object lifecycle: update(), hide(), and
/// raw-to-view-model conversion correctness.
///
/// Every state object that has a hide() method should clear all its
/// data. Every update() should correctly convert from protocol types
/// to view model types.

import MingaCore
import AppKit
import Testing
@testable import MingaUI
import Foundation
import MingaProtocol

// MARK: - CompletionState

@Suite("CompletionState Lifecycle")
struct CompletionStateLifecycleTests {
    @Test("update() converts raw items to view model")
    @MainActor func updateConverts() {
        let state = CompletionState()
        let raw = [
            Wire.CompletionItem(kind: 1, label: "def", detail: "keyword"),
            Wire.CompletionItem(kind: 6, label: "my_var", detail: "String.t()")
        ]
        state.update(visible: true, anchorRow: 5, anchorCol: 10,
                     selectedIndex: 1, rawItems: raw, documentation: docLines("Defines a function."))

        #expect(state.content?.anchorRow == 5)
        #expect(state.content?.anchorCol == 10)
        #expect(state.content?.selectedIndex == 1)
        #expect(state.content?.items.count == 2)
        #expect(state.content?.items[0].label == "def")
        #expect(state.content?.items[0].kind == .function)
        #expect(state.content?.items[1].label == "my_var")
        #expect(state.content?.items[1].detail == "String.t()")
        #expect(state.content?.documentation.map { $0.segments.map(\.text).joined() } == ["Defines a function."])
    }

    @Test("hide() clears all state")
    @MainActor func hideClearsAll() {
        let state = CompletionState()
        state.update(visible: true, anchorRow: 5, anchorCol: 10,
                     selectedIndex: 0,
                     rawItems: [Wire.CompletionItem(kind: 1, label: "x", detail: "")],
                     documentation: docLines("doc"))
        state.hide()

        #expect(state.content == nil)
    }
}

// MARK: - HoverPopupState

@Suite("HoverPopupState Lifecycle")
struct HoverPopupStateLifecycleTests {
    private func line(_ text: String) -> Wire.HoverLine {
        Wire.HoverLine(lineType: .text, segments: [
            Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: text),
        ])
    }

    @Test("composed payload and action install one complete content value")
    @MainActor func composedUpdate() {
        let state = HoverPopupState()
        state.update(
            visible: true,
            anchorRow: 2,
            anchorCol: 3,
            focused: false,
            scrollOffset: 0,
            rawLines: [line("composed")],
            openAction: .init(id: 72, showsActions: true, openLabel: "Open docs")
        )

        #expect(state.content?.offer == .init(id: 72, showsActions: true, openLabel: "Open docs"))
        #expect(state.content?.lines.first?.segments.first?.text == "composed")
    }

    @Test("action without current content is discarded")
    @MainActor func unmatchedAction() {
        let state = HoverPopupState()
        state.updateOpenAction(.init(id: 82, showsActions: true, openLabel: "Stale action"))
        state.update(visible: true, anchorRow: 4, anchorCol: 5, focused: true, scrollOffset: 0, rawLines: [line("later payload")])

        #expect(state.content?.offer == nil)
        #expect(state.content?.lines.first?.segments.first?.text == "later payload")
    }

    @Test("replacement retains active action while hide resets all content")
    @MainActor func replacementAndHide() {
        let state = HoverPopupState()
        state.update(visible: true, anchorRow: 1, anchorCol: 2, focused: false, scrollOffset: 0, rawLines: [line("old")])
        state.updateOpenAction(.init(id: 93, showsActions: false, openLabel: "Open"))
        state.update(visible: true, anchorRow: 6, anchorCol: 7, focused: true, scrollOffset: 1, rawLines: [line("skip"), line("replacement")])

        #expect(state.content?.anchorRow == 6)
        #expect(state.content?.visibleLines.first?.segments.first?.text == "replacement")
        #expect(state.content?.offer?.id == 93)

        state.update(visible: false, anchorRow: 0, anchorCol: 0, focused: false, scrollOffset: 0, rawLines: [])
        #expect(state.content == nil)

        state.update(visible: true, anchorRow: 8, anchorCol: 9, focused: false, scrollOffset: 0, rawLines: [line("fresh")])
        #expect(state.content?.lines.first?.segments.first?.text == "fresh")
        #expect(state.content?.offer == nil)
    }
}

// MARK: - SignatureHelpState

@Suite("SignatureHelpState Lifecycle")
struct SignatureHelpStateLifecycleTests {
    private func signature(_ label: String, parameter: String) -> Wire.Signature {
        Wire.Signature(label: label, documentation: "docs \(label)", parameters: [
            Wire.SignatureParameter(label: parameter, documentation: "docs \(parameter)"),
        ])
    }

    @Test("replace, hide, and show install one complete presentation")
    @MainActor func replacementLifecycle() {
        let state = SignatureHelpState()
        state.update(visible: true, anchorRow: 2, anchorCol: 3, activeSignature: 0, activeParameter: 0, rawSignatures: [signature("old(a)", parameter: "a")])
        state.update(visible: true, anchorRow: 5, anchorCol: 6, activeSignature: 0, activeParameter: 0, rawSignatures: [signature("replacement(b)", parameter: "b")])

        #expect(state.content?.anchorRow == 5)
        #expect(state.content?.signatures.map(\.label) == ["replacement(b)"])
        #expect(state.content?.signatures.first?.parameters.first?.documentation == "docs b")

        state.update(visible: false, anchorRow: 0, anchorCol: 0, activeSignature: 0, activeParameter: 0, rawSignatures: [])
        #expect(state.content == nil)

        state.update(visible: true, anchorRow: 7, anchorCol: 8, activeSignature: 0, activeParameter: 0, rawSignatures: [signature("fresh(c)", parameter: "c")])
        #expect(state.content?.signatures.map(\.label) == ["fresh(c)"])
    }
}

// MARK: - FloatPopupState

@Suite("FloatPopupState Lifecycle")
struct FloatPopupStateLifecycleTests {
    @Test("replace, hide, and show install one complete presentation")
    @MainActor func replacementLifecycle() {
        let state = FloatPopupState()
        state.update(visible: true, width: 40, height: 10, title: "Old", lines: ["old"])
        state.update(visible: true, width: 60, height: 20, title: "Replacement", lines: ["replacement"])

        #expect(state.content?.title == "Replacement")
        #expect(state.content?.width == 60)
        #expect(state.content?.height == 20)
        #expect(state.content?.lines == ["replacement"])

        state.update(visible: false, width: 0, height: 0, title: "", lines: [])
        #expect(state.content == nil)

        state.update(visible: true, width: 30, height: 8, title: "Fresh", lines: ["fresh"])
        #expect(state.content?.title == "Fresh")
        #expect(state.content?.lines == ["fresh"])
    }
}

// MARK: - WhichKeyState

@Suite("WhichKeyState Lifecycle")
struct WhichKeyStateLifecycleTests {
    private static let model = Wire.WhichKey(
        visible: true, path: "SPC a",
        breadcrumb: [.init(key: "SPC", path: "SPC"), .init(key: "a", label: "Agent", path: "SPC a")],
        count: "· 1",
        entries: [
            .init(kind: 0, key: "a", label: "Agent view", section: "Tasks"),
            .init(kind: 0, key: "n", label: "New session", section: "Tasks"),
            .init(kind: 1, key: "q", label: "Queue ›", section: "Conversation"),
            .init(kind: 1, key: "S", label: "Session ›", section: "More"),
        ])

    @Test("update() keeps the model and groups consecutive entries into sections")
    @MainActor func updateGroupsSections() {
        let state = WhichKeyState()
        state.update(Self.model)

        #expect(state.visible == true)
        #expect(state.path == "SPC a")
        #expect(state.breadcrumb.map(\.label) == ["", "Agent"])
        #expect(state.sections.map(\.title) == ["Tasks", "Conversation", "More"])
        #expect(state.sections[0].entries.map(\.key) == ["a", "n"])
        #expect(state.sections[1].entries[0].isGroup == true)
    }

    @Test("hide() clears all state")
    @MainActor func hideClearsAll() {
        let state = WhichKeyState()
        state.update(Self.model)
        state.hide()

        #expect(state.visible == false)
        #expect(state.entries.isEmpty)
    }

    @Test("A long section splits into columns filled top to bottom")
    @MainActor func longSectionSplits() {
        let entries = (0..<5).map { Wire.WhichKeyEntry(kind: 0, key: $0 == 4 ? "SPC" : "\($0)", label: "Row \($0)", section: "Often") }
        let state = WhichKeyState(model: Wire.WhichKey(visible: true, path: "SPC", entries: entries))
        let columns = WhichKeyLayout.columns(state.sections, maxRows: 3, displayScale: 2)

        #expect(columns.map { $0.entries.map(\.key) } == [["0", "1", "2"], ["3", "SPC"]])
        #expect(columns.map(\.title) == ["Often", ""])
    }

    @Test("Small unnamed submenus distribute evenly across columns inside the full-width tray")
    @MainActor func smallSubmenusDistributeEvenly() {
        let five = (1...5).map { Wire.WhichKeyEntry(kind: 0, key: "\($0)", label: "Action \($0)") }
        let fiveCols = WhichKeyLayout.columns([WhichKeySection(id: 0, title: "", entries: five)], maxRows: 12, columnCount: 4, displayScale: 2)
        #expect(fiveCols.map(\.entries.count) == [2, 1, 1, 1])

        let three = (1...3).map { Wire.WhichKeyEntry(kind: 0, key: "\($0)", label: "Quit \($0)") }
        let threeCols = WhichKeyLayout.columns([WhichKeySection(id: 0, title: "", entries: three)], maxRows: 12, columnCount: 4, displayScale: 2)
        #expect(threeCols.map(\.entries.count) == [1, 1, 1])

        let two = (1...2).map { Wire.WhichKeyEntry(kind: 0, key: "\($0)", label: "Queue \($0)") }
        let twoCols = WhichKeyLayout.columns([WhichKeySection(id: 0, title: "", entries: two)], maxRows: 12, columnCount: 4, displayScale: 2)
        #expect(twoCols.map(\.entries.count) == [1, 1])
    }
}

// MARK: - PickerState

@Suite("PickerState Lifecycle")
struct PickerStateLifecycleTests {
    @Test("update() converts raw items with match positions and flags")
    @MainActor func updateConverts() {
        let state = PickerState()
        let raw = [
            Wire.PickerItem(iconColor: 0x51AFEF, flags: 0x00, label: "editor.ex",
                         description: "lib/minga/editor.ex", annotation: "500 lines",
                         matchPositions: [0, 3]),
            Wire.PickerItem(iconColor: 0x98BE65, flags: 0x02, label: "test.ex",
                         description: "test/test.ex", annotation: "",
                         matchPositions: [])
        ]

        state.update(visible: true, selectedIndex: 0, filteredCount: 2,
                     totalCount: 50, title: "Find File", query: "edi",
                     hasPreview: true, rawItems: raw,
                     modePrefix: ">")

        #expect(state.visible == true)
        #expect(state.title == "Find File")
        #expect(state.query == "edi")
        #expect(state.modePrefix == ">")
        #expect(state.hasPreview == true)
        #expect(state.filteredCount == 2)
        #expect(state.totalCount == 50)
        #expect(state.items.count == 2)
        #expect(state.items[0].isActive == false)
        #expect(state.items[0].matchPositions == [0, 3])
        #expect(state.items[0].hasStatus == false)
        #expect(state.items[1].hasStatus == false)
    }

    @Test("update() carries the status chip and the current-value flag")
    @MainActor func updateCarriesStatusAndActive() {
        let state = PickerState()
        let model = Wire.PickerItem(iconColor: 0, flags: 0x08, label: "Claude Opus 4",
                                    description: "Claude (subscription) · Claude Max · 5h limit resets 3:59 PM",
                                    annotation: "★ favorite", matchPositions: [], activationID: 1,
                                    status: "Limit reached", statusTone: .error)
        let file = Wire.PickerItem(iconColor: 0, flags: 0x02, label: "editor.ex",
                                   description: "lib/minga/editor.ex", annotation: "", matchPositions: [],
                                   activationID: 2)

        state.update(visible: true, selectedIndex: 0, filteredCount: 2,
                     totalCount: 2, title: "Models and connections", query: "",
                     hasPreview: false, rawItems: [model, file], modePrefix: "")

        #expect(state.items[0].isActive == true)
        #expect(state.items[0].status == "Limit reached")
        #expect(state.items[0].statusTone == .error)
        #expect(state.items[0].hasStatus == true)
        #expect(state.items[1].isActive == false)
        #expect(state.items[1].hasStatus == false)
    }

    @Test("only a row with a status chip and a description stacks, and the list height sums each row")
    @MainActor func stackedRowHeights() {
        func item(_ id: Int, _ description: String, status: String) -> PickerItem {
            let tone: Wire.PickerStatusTone = status.isEmpty ? .absent : .ready
            return PickerItem(id: id, iconColor: 0, label: "row \(id)", description: description, annotation: "",
                              matchPositions: [], status: status, statusTone: tone)
        }
        let stacked = item(0, "Claude (subscription) · Claude Max · 5h limit resets 2:50 PM", status: "Ready · 70%")
        let chipOnly = item(1, "", status: "Ready")
        let path = item(2, "lib/minga/editor.ex", status: "")
        let toneWithoutText = PickerItem(id: 3, iconColor: 0, label: "row 3", description: "detail", annotation: "",
                                         matchPositions: [], status: "", statusTone: .ready)

        #expect(stacked.stacksDescription == true)
        #expect(chipOnly.stacksDescription == false)
        #expect(path.stacksDescription == false)
        #expect(toneWithoutText.hasStatus == false)
        #expect(toneWithoutText.stacksDescription == false)
        #expect(PickerOverlay.rowHeight(stacked) == 48)
        #expect(PickerOverlay.rowHeight(chipOnly) == 28)
        #expect(PickerOverlay.rowHeight(path) == 28)
        let mixed = [stacked, chipOnly, path, stacked]
        let summed: CGFloat = 48 + 28 + 28 + 48
        #expect(PickerOverlay.listContentHeight(mixed) == summed)
        #expect(PickerOverlay.listContentHeight(mixed) == mixed.map(PickerOverlay.rowHeight).reduce(0, +))
        #expect(PickerOverlay.listContentHeight([]) == CGFloat(0))
    }

    @Test("a row's spoken label names it, then its status, then its description")
    @MainActor func rowAccessibilityLabel() {
        let model = PickerItem(id: 0, iconColor: 0, label: "Claude Opus 4", description: "Claude Max", annotation: "",
                               matchPositions: [], isActive: true, status: "Checking…",
                               statusTone: .checking)
        let file = PickerItem(id: 1, iconColor: 0, label: "editor.ex", description: "lib/minga", annotation: "",
                              matchPositions: [])

        #expect(PickerOverlay.rowAccessibilityLabel(model) == "Claude Opus 4, Checking…, Claude Max")
        #expect(PickerOverlay.rowAccessibilityLabel(file) == "editor.ex, lib/minga")
    }

    @Test("updatePreview() converts styled segments")
    @MainActor func updatePreviewConverts() {
        let state = PickerState()
        let lines: [Wire.PickerPreviewLine] = [
            [Wire.PickerPreviewSegment(fgColor: 0xFF0000, bold: true, text: "def ")],
            [Wire.PickerPreviewSegment(fgColor: 0x00FF00, bold: false, text: "  :ok")]
        ]
        state.updatePreview(lines: lines)

        #expect(state.previewLines.count == 2)
        #expect(state.previewLines[0].segments[0].text == "def ")
        #expect(state.previewLines[0].segments[0].bold == true)
    }

    @Test("hide() clears items and preview")
    @MainActor func hideClearsAll() {
        let state = PickerState()
        state.update(visible: true, selectedIndex: 0, filteredCount: 1,
                     totalCount: 1, title: "Test", query: "q",
                     hasPreview: true,
                     rawItems: [Wire.PickerItem(iconColor: 0, flags: 0, label: "x",
                                             description: "", annotation: "",
                                             matchPositions: [])],
                     modePrefix: "#")
        state.updatePreview(lines: [[Wire.PickerPreviewSegment(fgColor: 0, bold: false, text: "x")]])

        state.hide()

        #expect(state.visible == false)
        #expect(state.items.isEmpty)
        #expect(state.previewLines.isEmpty)
        #expect(state.modePrefix == "")
        #expect(state.hasPreview == false)
    }
}

// MARK: - FileTreeState

@Suite("FileTreeState Lifecycle")
struct FileTreeStateLifecycleTests {
    @Test("update() converts raw entries and sets projectRoot")
    @MainActor func updateConverts() {
        let state = FileTreeState()
        let raw = [
            stateWireFileTreeEntry(pathHash: 0xAABB, isDir: true, isExpanded: true,
                                   id: "/project/lib", path: "/project/lib", name: "lib", relPath: "lib"),
            stateWireFileTreeEntry(pathHash: 0xCCDD, isSelected: true,
                                   id: "/project/lib/editor.ex", path: "/project/lib/editor.ex", name: "editor.ex", relPath: "lib/editor.ex")
        ]
        state.update(version: 1, selectedId: "/project/lib/editor.ex", focused: true, treeWidth: 30, rootPath: "/project", rawEntries: raw)

        #expect(state.visible == true)
        #expect(state.focused == true)
        #expect(state.selectedIndex == 1)
        #expect(state.projectRoot == "/project")
        #expect(state.treeState == .ready)
        #expect(state.entries.count == 2)
        #expect(state.entries[0].isDir == true)
        #expect(state.entries[0].name == "lib")
        #expect(state.entries[1].isSelected == true)
        #expect(state.entries[1].relPath == "lib/editor.ex")
    }

    @Test("update() preserves explicit empty loading and error states")
    @MainActor func updatePreservesExplicitStates() {
        let state = FileTreeState()

        state.update(version: 2, selectedId: "", focused: false, treeWidth: 30, rootPath: "/project", rawEntries: [], treeState: 1)
        #expect(state.visible == true)
        #expect(state.treeState == .loading)

        state.update(version: 2, selectedId: "", focused: false, treeWidth: 30, rootPath: "/project", rawEntries: [], treeState: 2)
        #expect(state.visible == true)
        #expect(state.treeState == .empty)

        state.update(version: 2, selectedId: "", focused: false, treeWidth: 30, rootPath: "/project", rawEntries: [], treeState: 4, errorReason: "permission denied")
        #expect(state.visible == true)
        #expect(state.treeState == .error)
        #expect(state.errorReason == "permission denied")
    }

    @Test("fullPath() uses BEAM-supplied absolute path")
    @MainActor func fullPathComputation() {
        let state = FileTreeState()
        state.update(version: 1, selectedId: "/home/user/project/lib/editor.ex", focused: false, treeWidth: 30, rootPath: "/home/user/project",
                     rawEntries: [stateWireFileTreeEntry(pathHash: 1,
                                                         id: "/home/user/project/lib/editor.ex",
                                                         path: "/home/user/project/lib/editor.ex",
                                                         name: "editor.ex",
                                                         relPath: "lib/editor.ex")])

        let path = state.fullPath(for: state.entries[0])
        #expect(path == "/home/user/project/lib/editor.ex")
    }

    @Test("hide(rootPath:) clears entries while preserving supplied projectRoot")
    @MainActor func hideWithRootClearsEntriesOnly() {
        let state = FileTreeState()
        state.update(version: 1, selectedId: "/project/a", focused: true, treeWidth: 30, rootPath: "/project",
                     rawEntries: [stateWireFileTreeEntry(pathHash: 1, isEditing: true,
                                                         id: "/project/a", path: "/project/a", name: "a", relPath: "a")])
        #expect(state.editingIndex == 0)

        state.hide(rootPath: "/project")

        #expect(state.visible == false)
        #expect(state.entries.isEmpty)
        #expect(state.editingIndex == nil)
        #expect(state.projectRoot == "/project")
    }

    @Test("hide() clears projectRoot when no root is supplied")
    @MainActor func hideWithoutRootClearsProjectRoot() {
        let state = FileTreeState()
        state.update(version: 1, selectedId: "/project/a", focused: false, treeWidth: 30, rootPath: "/project",
                     rawEntries: [stateWireFileTreeEntry(pathHash: 1,
                                                         id: "/project/a", path: "/project/a", name: "a", relPath: "a")])

        state.hide()

        #expect(state.visible == false)
        #expect(state.entries.isEmpty)
        #expect(state.projectRoot == "")
    }

    @Test("same-generation reorder retains preview by file-tree item ID")
    @MainActor func reorderRetainsPreviewByID() {
        let localNavigationFlag: UInt8 = 0x20
        let state = FileTreeState()
        let a = stateWireFileTreeEntry(pathHash: 1, id: "/project/a", path: "/project/a", name: "a", relPath: "a")
        let b = stateWireFileTreeEntry(pathHash: 2, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        state.update(version: 4, generation: 7, treeFlags: localNavigationFlag, selectedId: "/project/a", focused: true, treeWidth: 30, rootPath: "/project", rawEntries: [a, b])
        #expect(state.previewNavigation(delta: 1))

        state.update(version: 4, generation: 7, treeFlags: localNavigationFlag, selectedId: "/project/a", focused: true, treeWidth: 30, rootPath: "/project", rawEntries: [b, a])
        #expect(state.selectedId == "/project/b")
        #expect(state.selectedIndex == 0)

        state.update(version: 4, generation: 8, treeFlags: localNavigationFlag, selectedId: "/project/a", focused: true, treeWidth: 30, rootPath: "/project", rawEntries: [b, a])
        #expect(state.selectedId == "/project/a")
        #expect(state.selectedIndex == 1)
    }
}

private func stateWireFileTreeEntry(
    pathHash: UInt32,
    isDir: Bool = false,
    isExpanded: Bool = false,
    isSelected: Bool = false,
    isEditing: Bool = false,
    id: String,
    path: String,
    name: String,
    relPath: String
) -> Wire.FileTreeEntry {
    Wire.FileTreeEntry(
        pathHash: pathHash,
        id: id,
        path: path,
        isDir: isDir,
        isExpanded: isExpanded,
        isSelected: isSelected,
        isFocused: false,
        isActive: false,
        isDirty: false,
        isEditing: isEditing,
        isLastChild: false,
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
        editingType: isEditing ? 2 : 0xFF,
        editingText: isEditing ? name : ""
    )
}

// MARK: - AgentChatState

@Suite("AgentChatState Lifecycle")
struct AgentChatStateLifecycleTests {
    @Test("update() leaves resident messages unchanged")
    @MainActor func updateLeavesMessagesUnchanged() {
        let state = AgentChatState()
        state.seed(messages: [.user(id: 1, text: "hello")])
        state.update(visible: true, status: .thinking, model: "claude", thinkingLevel: "high", prompt: "fix bug",
                     promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
                     promptMode: .insert, promptVisibleRows: 1,
                     promptCompletion: nil)

        #expect(state.visible == true)
        #expect(state.status == .thinking)
        #expect(state.model == "claude")
        #expect(state.thinkingLevel == "high")
        #expect(state.prompt == "fix bug")
        #expect(state.messages.count == 1)
    }

    @Test("hide() clears all state")
    @MainActor func hideClearsAll() {
        let state = AgentChatState()
        state.update(visible: true, status: .thinking, model: "claude", thinkingLevel: "medium", prompt: "test",
                     promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
                     promptMode: .insert, promptVisibleRows: 1,
                     promptCompletion: nil)
        state.seed(messages: [.user(id: 1, text: "hi")])
        state.hide()

        #expect(state.visible == false)
        #expect(state.messages.isEmpty)
    }
}

// MARK: - AgentChatState resident transcript (0x86)

/// Sends transcript updates through the shared Rust core, which holds the transcript, and reads what the chat publishes.
@MainActor
private final class TranscriptFeed {
    let harness = CoreFrameHarness()
    let gui = GUIState()
    let dispatcher: CommandDispatcher
    private var frameSeq: UInt32 = 0
    private var lastApplied: UInt32 = 0
    private(set) var lastResult: FrameTransactionResult?

    var state: AgentChatState { gui.agentChatState }

    init() {
        dispatcher = harness.makeDispatcher(guiState: gui)
        dispatcher.onTransactionResult = { [unowned self] in lastResult = $0 }
    }

    /// Sends one frame holding `update`; returns whether the core applied it.
    @discardableResult
    func send(_ update: TranscriptWire.Update, epoch: UInt32, truncated: Bool = false, _ messages: [ChatMessageEntry]) -> Bool {
        frameSeq += 1
        let commands = lastApplied == 0
            ? CoreFrameHarness.keyframe(frameSeq: frameSeq)
            : CoreFrameHarness.delta(frameSeq: frameSeq, base: lastApplied)
        harness.send(commands, to: dispatcher, coreOnly: TranscriptWire.agentTranscript(update, epoch: epoch, truncated: truncated, messages))
        guard case .applied = lastResult else { return false }
        lastApplied = frameSeq
        return true
    }
}

@Suite("AgentChatState transcript from the core")
struct AgentChatTranscriptTests {
    private func user(_ id: Int, _ text: String) -> ChatMessageEntry { .user(id: id, text: text) }
    private func assistant(_ id: Int, _ text: String) -> ChatMessageEntry { .assistant(id: id, text: text) }

    private func text(_ entry: ChatMessageEntry) -> String? {
        switch entry {
        case .user(_, let text), .assistant(_, let text): text
        default: nil
        }
    }

    @Test("full_replace swaps the array and adopts the epoch")
    @MainActor func fullReplace() {
        let feed = TranscriptFeed()
        #expect(feed.send(.fullReplace, epoch: 5, [user(1, "a"), assistant(2, "b")]))

        #expect(feed.state.transcriptEpoch == 5)
        #expect(feed.state.messages.map(\.id) == [1, 2])
    }

    @Test("full_replace maps every retained message kind")
    @MainActor func fullReplaceMapsEveryKind() {
        let run = Wire.StyledTextRun(text: "x", fgR: 1, fgG: 2, fgB: 3, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: true, code: false, linkURL: "https://example.test")
        let block = Wire.AgentMarkdownBlock(id: 1, kind: .paragraph, flags: 1, lines: [[run]], level: 0, indent: 0, ordered: false, ordinal: 0, height: 1, language: "", label: "", targetPath: "", capabilityFlags: 0)
        let offer = Wire.ApprovalOffer(accessLines: ["Network access", "Why: fetch"], ruleText: "`gh pr view` with network", actions: [.init(key: "y", decision: .approve, label: "Allow once"), .init(key: "l", decision: .approveRuleSession, label: "Trust `gh pr view` with network for this session")])
        let messages: [ChatMessageEntry] = [
            .user(id: 1, text: "u"),
            .assistant(id: 2, text: "a"),
            .styledAssistant(id: 3, lines: [[run]]),
            .assistantMarkdown(id: 4, blocks: [block]),
            .thinking(id: 5, text: "t", collapsed: true, durationMs: 4_200),
            .toolCall(id: 6, name: "read", summary: "s", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 2, result: "r", previewKind: 3, previewLines: ["lib.ex"]),
            .styledToolCall(id: 7, name: "run", summary: "s2", status: 2, isError: true, collapsed: false, autoApprovedScope: 2, durationMs: 3, resultLines: [[run]], previewKind: 1, previewLines: ["-old", "+new"]),
            .approvalToolCall(id: 8, name: "edit", summary: "needs ok", toolCallId: "tc", sessionId: "session-a", requestId: "request-a", previewKind: 2, previewLines: ["mix test"], offer: offer),
            .system(id: 9, text: "sys", isError: true),
            .usage(id: 10, input: 1, output: 2, cacheRead: 3, cacheWrite: 4, costMicros: 5),
            .sentNow(id: 11, text: "now"),
        ]
        let feed = TranscriptFeed()
        #expect(feed.send(.fullReplace, epoch: 9, messages))
        let state = feed.state

        #expect(state.messages.map(\.id) == Array(1...11))
        guard case .user(1, "u") = state.messages[0] else { Issue.record("expected user"); return }
        guard case .assistant(2, "a") = state.messages[1] else { Issue.record("expected assistant"); return }
        guard case .styledAssistant(3, let styledLines) = state.messages[2] else { Issue.record("expected styled assistant"); return }
        #expect(styledLines[0][0].linkURL == "https://example.test")
        #expect(styledLines[0][0].underline && styledLines[0][0].fgB == 3)
        guard case .assistantMarkdown(4, let blocks) = state.messages[3] else { Issue.record("expected markdown"); return }
        #expect(blocks[0].isComplete)
        guard case .thinking(5, "t", true, 4_200) = state.messages[4] else { Issue.record("expected thinking"); return }
        guard case .toolCall(6, "read", "s", 1, false, true, 1, 2, "r", 3, let toolPreview, nil, nil, _) = state.messages[5] else { Issue.record("expected tool"); return }
        #expect(toolPreview == ["lib.ex"])
        guard case .styledToolCall(7, "run", "s2", 2, true, false, 2, 3, let resultLines, 1, let styledPreview, nil, nil, _) = state.messages[6] else { Issue.record("expected styled tool"); return }
        #expect(resultLines[0][0].underline)
        #expect(styledPreview == ["-old", "+new"])
        guard case .approvalToolCall(8, "edit", "needs ok", "tc", "session-a", "request-a", 2, let approvalPreview, let approvalOffer) = state.messages[7] else { Issue.record("expected approval"); return }
        #expect(approvalPreview == ["mix test"])
        #expect(approvalOffer == offer)
        guard case .system(9, "sys", true) = state.messages[8] else { Issue.record("expected system"); return }
        guard case .usage(10, 1, 2, 3, 4, 5) = state.messages[9] else { Issue.record("expected usage"); return }
        guard case .sentNow(11, "now") = state.messages[10] else { Issue.record("expected sent now"); return }
    }

    @Test("tool calls carry their retained output, source and folder recovery offers and their step")
    @MainActor func toolCallOffers() {
        let retained = Wire.RetainedOutputOffer(high: 7, low: 9)
        let source = Wire.TranscriptSourceOffer(high: 25, low: 27, label: "café.ex")
        let recovery = Wire.FolderRecoveryOffer(high: 11, low: 13, label: "New conversation in folder…", keyHint: "SPC a f")
        let feed = TranscriptFeed()
        #expect(feed.send(.fullReplace, epoch: 1, [
            .toolCall(id: 1, name: "bash", summary: "s", status: 1, isError: false, collapsed: true, autoApprovedScope: 0, durationMs: 1, result: "r", previewKind: 0, previewLines: [], retainedOutputOffer: retained, step: Wire.ToolStep(text: "Ran", state: 4)),
            .toolCall(id: 2, name: "bash", summary: "s", status: 1, isError: false, collapsed: true, autoApprovedScope: 0, durationMs: 1, result: "r", previewKind: 0, previewLines: [], retainedOutputOffer: retained, sourceOffer: source, step: Wire.ToolStep(text: "Read", state: 6)),
            .toolCall(id: 3, name: "bash", summary: "s", status: 3, isError: true, collapsed: true, autoApprovedScope: 0, durationMs: 1, result: "r", previewKind: 0, previewLines: [], step: Wire.ToolStep(text: "Stopped", state: 5, folderRecovery: recovery)),
            .styledToolCall(id: 4, name: "bash", summary: "s", status: 1, isError: false, collapsed: true, autoApprovedScope: 0, durationMs: 1, resultLines: [], previewKind: 0, previewLines: [], sourceOffer: source, step: Wire.ToolStep(text: "Wrote", state: 6)),
        ]))
        let messages = feed.state.messages
        guard case .toolCall(1, _, _, _, _, _, _, _, _, _, _, retained, nil, let step1) = messages[0] else { Issue.record("expected retained output"); return }
        #expect(step1 == Wire.ToolStep(text: "Ran", state: 4))
        guard case .toolCall(2, _, _, _, _, _, _, _, _, _, _, retained, source, _) = messages[1] else { Issue.record("expected source and retained output"); return }
        guard case .toolCall(3, _, _, _, _, _, _, _, _, _, _, nil, nil, let step3) = messages[2] else { Issue.record("expected folder recovery"); return }
        #expect(step3 == Wire.ToolStep(text: "Stopped", state: 5, folderRecovery: recovery))
        guard case .styledToolCall(4, _, _, _, _, _, _, _, _, _, _, nil, source, _) = messages[3] else { Issue.record("expected styled source"); return }
    }

    @Test("append adds new messages while keeping prior ids stable")
    @MainActor func appendNew() {
        let feed = TranscriptFeed()
        feed.send(.fullReplace, epoch: 5, [user(1, "a"), assistant(2, "b")])
        #expect(feed.send(.append(trimFront: 0, baseCount: 2), epoch: 5, [assistant(3, "c")]))

        #expect(feed.state.messages.map(\.id) == [1, 2, 3])
        #expect(text(feed.state.messages[0]) == "a")
    }

    @Test("append patches the streaming tail in place with a stable id")
    @MainActor func appendPatchTail() {
        let feed = TranscriptFeed()
        feed.send(.fullReplace, epoch: 5, [user(1, "a"), assistant(2, "hi")])
        // Re-send the last message (same id 2) with grown content; base keeps only the first.
        #expect(feed.send(.append(trimFront: 0, baseCount: 1), epoch: 5, [assistant(2, "hi there")]))

        #expect(feed.state.messages.map(\.id) == [1, 2])
        #expect(text(feed.state.messages[1]) == "hi there")
    }

    @Test("full_replace with a new epoch replaces the whole transcript")
    @MainActor func epochFlip() {
        let feed = TranscriptFeed()
        feed.send(.fullReplace, epoch: 1, [user(1, "a"), assistant(2, "b")])
        #expect(feed.send(.fullReplace, epoch: 2, [user(9, "fresh")]))

        #expect(feed.state.transcriptEpoch == 2)
        #expect(feed.state.messages.map(\.id) == [9])
    }

    @Test("the core rejects an append it cannot fit, and the published transcript is untouched", arguments: [
        // An append for another epoch.
        (UInt32(2), UInt32(0), UInt32(2)),
        // A base beyond the resident count.
        (UInt32(1), UInt32(0), UInt32(5)),
        // A base beyond the remainder after the front is trimmed: 2 + 2 > 3.
        (UInt32(1), UInt32(2), UInt32(2)),
    ])
    @MainActor func unfitAppendRejected(epoch: UInt32, trimFront: UInt32, baseCount: UInt32) {
        let feed = TranscriptFeed()
        feed.send(.fullReplace, epoch: 1, [user(1, "a"), assistant(2, "b"), assistant(3, "c")])
        let revision = feed.state.transcriptRevision
        #expect(!feed.send(.append(trimFront: trimFront, baseCount: baseCount), epoch: epoch, [assistant(4, "d")]))

        #expect(feed.state.messages.map(\.id) == [1, 2, 3])
        #expect(feed.state.transcriptEpoch == 1)
        #expect(feed.state.transcriptRevision == revision)
    }

    @Test("an append before any full_replace is rejected")
    @MainActor func appendBeforeSeedRejected() {
        let feed = TranscriptFeed()
        #expect(!feed.send(.append(trimFront: 0, baseCount: 0), epoch: 1, [user(1, "a")]))
        #expect(feed.state.messages.isEmpty)
    }

    @Test("append with trim_front evicts from the front before the upsert")
    @MainActor func appendTrimFrontEviction() {
        let feed = TranscriptFeed()
        feed.send(.fullReplace, epoch: 1, [user(1, "a"), assistant(2, "b"), assistant(3, "c")])
        #expect(feed.send(.append(trimFront: 1, baseCount: 2), epoch: 1, []))
        #expect(feed.state.messages.map(\.id) == [2, 3])
    }

    @Test("append combines front eviction with an in-place tail patch")
    @MainActor func appendTrimFrontWithPatch() {
        let feed = TranscriptFeed()
        feed.send(.fullReplace, epoch: 1, [user(1, "a"), assistant(2, "b"), assistant(3, "streaming")])
        #expect(feed.send(.append(trimFront: 1, baseCount: 1), epoch: 1, [assistant(3, "streaming done")]))

        #expect(feed.state.messages.map(\.id) == [2, 3])
        #expect(text(feed.state.messages[1]) == "streaming done")
    }

    @Test("append combines front eviction with a new trailing message")
    @MainActor func appendTrimFrontWithNew() {
        let feed = TranscriptFeed()
        feed.send(.fullReplace, epoch: 1, [user(1, "a"), assistant(2, "b")])
        #expect(feed.send(.append(trimFront: 1, baseCount: 1), epoch: 1, [assistant(3, "c")]))
        #expect(feed.state.messages.map(\.id) == [2, 3])
    }

    @Test("desync rule: applies on the resident_count == trim_front + base_count boundary")
    @MainActor func desyncBoundaryApplies() {
        let feed = TranscriptFeed()
        feed.send(.fullReplace, epoch: 1, [user(1, "a"), assistant(2, "b"), assistant(3, "c")])
        #expect(feed.send(.append(trimFront: 1, baseCount: 2), epoch: 1, [assistant(4, "d")]))
        #expect(feed.state.messages.map(\.id) == [2, 3, 4])
    }

    @Test("truncated flag is carried onto the state")
    @MainActor func truncatedFlag() {
        let feed = TranscriptFeed()
        feed.send(.fullReplace, epoch: 1, truncated: true, [user(1, "a")])
        #expect(feed.state.transcriptTruncated == true)

        // A later non-truncated frame clears the hint.
        feed.send(.append(trimFront: 0, baseCount: 1), epoch: 1, truncated: false, [assistant(2, "b")])
        #expect(feed.state.transcriptTruncated == false)
    }

    @Test("a streaming patch builds only the message it replaced, for short and long histories")
    @MainActor func streamingPatchBuildsOnlyTheTail() {
        for messageCount in [100, 10_000] {
            let feed = TranscriptFeed()
            let messages = (0..<messageCount).map { user($0 + 1, "resident \($0)") }
            feed.send(.fullReplace, epoch: 1, messages)
            let built = feed.dispatcher.mainTranscript.entriesBuilt
            #expect(built == messageCount)

            feed.send(.append(trimFront: 0, baseCount: UInt32(messageCount - 1)), epoch: 1, [assistant(messageCount, "replaced tail")])
            #expect(feed.dispatcher.mainTranscript.entriesBuilt == built + 1)
            #expect(feed.state.messages.count == messageCount)
            #expect(text(feed.state.messages[messageCount - 1]) == "replaced tail")
        }
    }
}

// MARK: - Native window profile

@Suite("Native window profile")
struct NativeWindowProfileTests {
#if DEBUG
    @Test("Source window geometry restores only for its own worktree and clears with the profile")
    @MainActor func nativeProfileStateIsolation() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first", isDirectory: true)
        let second = root.appendingPathComponent("second", isDirectory: true)
        for directory in [first, second] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        func profile(in directory: URL) -> AppState {
            AppState(applicationEnvironment: [
                "MINGA_DEV_PROFILE": directory.path,
                "XDG_STATE_HOME": directory.path
            ])
        }
        func window(size: NSSize) -> NSWindow {
            let origin = NSScreen.main?.visibleFrame.origin ?? .zero
            return NSWindow(
                contentRect: NSRect(origin: origin, size: size),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false
            )
        }

        let firstProfile = profile(in: first)
        let resizedWindow = window(size: NSSize(width: 600, height: 400))
        let firstWindowFrame = try #require(firstProfile.editorWindowFrame)
        firstWindowFrame.save(resizedWindow)

        let relaunched = profile(in: first)
        let other = profile(in: second)
        let restoredWindow = window(size: NSSize(width: 400, height: 300))
        let defaultFrame = restoredWindow.frame
        try #require(other.editorWindowFrame).restore(restoredWindow)
        #expect(restoredWindow.frame == defaultFrame)
        try #require(relaunched.editorWindowFrame).restore(restoredWindow)
        #expect(restoredWindow.frame.size == resizedWindow.frame.size)

        try FileManager.default.removeItem(at: first)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
        let reset = profile(in: first)
        restoredWindow.setFrame(defaultFrame, display: false)
        try #require(reset.editorWindowFrame).restore(restoredWindow)
        #expect(restoredWindow.frame == defaultFrame)
    }
#endif
}

// MARK: - GitStatusState

@Suite("GitStatusState Lifecycle")
struct GitStatusStateLifecycleTests {
    @Test("same-target refresh preserves the session but invalidates older controls")
    @MainActor func publishedRefreshPreservesSession() {
        let state = GitStatusState()
        publish(state, branchName: "main", lastCommitMessage: "old subject")
        state.updateDraft("typed subject\n\nbody", for: 1)
        state.setAmendMode(true, for: 1)
        state.toggleSection(.changed)

        publish(state, lastCommitMessage: "new subject", panelID: 2)
        #expect(state.canSubmit)
        state.updateDraft("late editor event", for: 1)
        state.setAmendMode(false, for: 1)
        #expect(state.submit(panelID: 1) == nil)
        state.hide()
        #expect(!state.canSubmit)
        #expect(state.snapshot.commitTargetID == 0)
        publish(state, lastCommitMessage: "new subject", panelID: 3)

        #expect(state.snapshot.commitTargetID == 101)
        #expect(state.snapshot.lastCommitMessage == "new subject")
        #expect(state.session.draft == "typed subject\n\nbody")
        #expect(state.session.amendMode == true)
        #expect(state.session.collapsedSections == [.changed])
        #expect(state.submit(panelID: 3) == GitCommitSubmission(panelID: 3, action: .amend, message: "typed subject\n\nbody"))
    }

    @Test("amend prefill handles empty, whitespace, typed, multiline, and repeated toggles")
    @MainActor func amendPrefillMatrix() {
        let empty = GitStatusState()
        publish(empty, lastCommitMessage: "previous subject")
        empty.setAmendMode(true, for: 1)
        empty.setAmendMode(true, for: 1)
        #expect(empty.session.draft == "previous subject")

        let whitespace = GitStatusState()
        publish(whitespace, lastCommitMessage: "previous subject")
        whitespace.updateDraft(" \n\t", for: 1)
        whitespace.setAmendMode(true, for: 1)
        #expect(whitespace.session.draft == "previous subject")

        let typed = GitStatusState()
        publish(typed, lastCommitMessage: "previous subject")
        typed.updateDraft("typed subject\n\nbody", for: 1)
        typed.setAmendMode(true, for: 1)
        typed.setAmendMode(false, for: 1)
        typed.setAmendMode(true, for: 1)
        #expect(typed.session.draft == "typed subject\n\nbody")
    }

    @Test("normal and amend submissions capture intent before resetting only draft state")
    @MainActor func submissionTransitions() {
        let normal = GitStatusState()
        let staged = GitStatusEntry(pathHash: 1, section: .staged, status: .modified, path: "lib/a.ex")
        publish(normal, entries: [staged], lastCommitMessage: "previous subject")
        normal.updateDraft("  normal subject\n\nbody  ", for: 1)
        normal.toggleSection(.staged)
        let publishedBeforeSubmit = normal.snapshot

        #expect(normal.submit(panelID: 1) == GitCommitSubmission(panelID: 1, action: .commit, message: "normal subject\n\nbody"))
        #expect(normal.session.draft.isEmpty)
        #expect(normal.session.amendMode == false)
        #expect(normal.session.collapsedSections == [.staged])
        #expect(normal.snapshot == publishedBeforeSubmit)

        let amend = GitStatusState()
        publish(amend, entries: [], lastCommitMessage: "previous subject")
        amend.setAmendMode(true, for: 1)
        #expect(amend.submit(panelID: 1) == GitCommitSubmission(panelID: 1, action: .amend, message: "previous subject"))
        #expect(amend.session.draft.isEmpty)
        #expect(amend.session.amendMode == false)

        let unavailable = GitStatusState()
        publish(unavailable, entries: [])
        unavailable.updateDraft("not staged", for: 1)
        #expect(unavailable.submit(panelID: 1) == nil)
        #expect(unavailable.session.draft == "not staged")
    }

    @Test("a held draft and amend selection cannot migrate to a replacement repository")
    @MainActor func replacementTargetCannotRetargetDraft() {
        let state = GitStatusState()
        let staged = GitStatusEntry(pathHash: 1, section: .staged, status: .modified, path: "lib/a.ex")
        publish(state, entries: [staged], panelID: 41)
        state.updateDraft("original subject", for: 41)
        state.setAmendMode(true, for: 41)

        publish(state, entries: [staged], panelID: 42, commitTargetID: 102, entryBasePath: "/other")
        state.updateDraft("late editor event", for: 41)
        #expect(state.session.draft == "original subject")
        #expect(!state.canSubmit)
        #expect(state.submit(panelID: 41) == nil)
        #expect(state.submit(panelID: 42) == nil)
        state.updateDraft("edited but not cleared", for: 42)
        #expect(!state.canSubmit)
        #expect(state.submit(panelID: 42) == nil)

        state.updateDraft("", for: 42)
        #expect(!state.session.amendMode)
        state.updateDraft("new subject", for: 42)
        #expect(state.canSubmit)
        #expect(state.submit(panelID: 41) == nil)
        #expect(state.submit(panelID: 42) == GitCommitSubmission(panelID: 42, action: .commit, message: "new subject"))
    }

    @MainActor
    private func publish(_ state: GitStatusState, branchName: String = "main", entries: [GitStatusEntry] = [], lastCommitMessage: String = "", panelID: UInt64 = 1, commitTargetID: UInt64 = 101, entryBasePath: String = "/repo") {
        state.update(repoState: .normal, branchName: branchName, ahead: 0, behind: 0, syncing: false, entries: entries, toast: nil, entryBasePath: entryBasePath, lastCommitMessage: lastCommitMessage, stashCount: 0, panelID: panelID, commitTargetID: commitTargetID)
    }
}

// MARK: - StatusBarState

@Suite("StatusBarState Lifecycle")
struct StatusBarStateLifecycleTests {
    @Test("modeName maps all mode values")
    @MainActor func modeNames() {
        let state = StatusBarState()
        state.mode = .normal; #expect(state.modeName == "NORMAL")
        state.mode = .insert; #expect(state.modeName == "INSERT")
        state.mode = .visual; #expect(state.modeName == "VISUAL")
        state.mode = .command; #expect(state.modeName == "COMMAND")
        state.mode = .operatorPending; #expect(state.modeName == "O-PENDING")
        state.mode = .search; #expect(state.modeName == "SEARCH")
        state.mode = .replace; #expect(state.modeName == "REPLACE")
        state.mode = .unknown(rawValue: 255); #expect(state.modeName == "NORMAL")
    }

    @Test("computed flags work correctly")
    @MainActor func computedFlags() {
        let state = StatusBarState()
        state.flags = [.hasLSP, .hasGit]
        #expect(state.hasLsp == true)
        #expect(state.hasGit == true)

        state.flags = []
        #expect(state.hasLsp == false)
        #expect(state.hasGit == false)
    }

    @Test("isInsertMode and isAgentWindow")
    @MainActor func computedBooleans() {
        let state = StatusBarState()
        state.mode = .insert; #expect(state.isInsertMode == true)
        state.mode = .normal; #expect(state.isInsertMode == false)
        state.contentKind = .agent; #expect(state.isAgentWindow == true)
        state.contentKind = .buffer; #expect(state.isAgentWindow == false)
    }
}
