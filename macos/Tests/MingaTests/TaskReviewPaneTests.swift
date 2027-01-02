import MingaCore
import AppKit
import Foundation
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing

@Suite("Native task Review pane", .serialized)
@MainActor
struct TaskReviewPaneTests {
    private typealias Node = Wire.TaskReview.Node
    private typealias Field = Wire.TaskReview.Field

    @Test("Semantic decode preserves the exact UTF-8 field range, command availability, and offer")
    func decodeReview() throws {
        var payload = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.bigEndian) { payload.append(contentsOf: $0) } }
        func string16(_ text: String) { append(UInt16(text.utf8.count)); payload.append(contentsOf: text.utf8) }
        func string32(_ text: String) { append(UInt32(text.utf8.count)); payload.append(contentsOf: text.utf8) }
        append(UInt16(7)); append(UInt64(0x0102030405060708)); append(UInt64(99))
        append(UInt32.max); append(UInt32(0)); append(UInt8(1)); append(UInt32(1))
        string16("act:keep"); string16(""); append(UInt8(1)); append(UInt32(0xFFFFFFF1)); append(UInt8(0)); append(UInt16(1))
        append(UInt8(9)); append(UInt8(0)); append(UInt8(4)); append(UInt32(3)); append(UInt32(5)); string32("é")
        var framed = Data([OP_GUI_TASK_REVIEW])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { framed.append(contentsOf: $0) }
        framed.append(payload)
        // The shared Rust core decodes the review; the pane on window 7 shows the document built from its snapshot.
        func committedReview(_ bytes: Data) throws -> Wire.TaskReviewDocument? {
            let gui = GUIState()
            let harness = CoreFrameHarness()
            let dispatcher = harness.makeDispatcher(guiState: gui)
            harness.send(CoreFrameHarness.keyframe(frameSeq: 1, [.guiWindowContent(data: try windowContent(anchor: 0))]), to: dispatcher, coreOnly: bytes)
            return gui.taskReviewPaneState.panes.first?.document
        }
        let review = try #require(try committedReview(framed))
        #expect(review.windowID == 7)
        #expect(review.generation == 0x0102030405060708)
        #expect(review.offer == 99)
        #expect(review.selectedLine == nil)
        #expect(review.pinned.first?.line == 0xFFFFFFF1)
        #expect(review.pinned.first?.fields == [.init(role: .keepKey, state: 0, action: 4, firstByte: 3, lastByte: 5, text: "é")])
        // The core refuses a truncated review, so its frame never publishes.
        #expect(try committedReview(framed.dropLast()) == nil)
    }

    @Test("A review whose fold and selection name no node is shown with neither, not dropped after its frame is acknowledged")
    func unresolvedFoldAndSelection() throws {
        var payload = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.bigEndian) { payload.append(contentsOf: $0) } }
        func string16(_ text: String) { append(UInt16(text.utf8.count)); payload.append(contentsOf: text.utf8) }
        // Window 7, generation 3, offer 1, selected line 9, one closed group on line 4, then one expandable file node on line 0.
        append(UInt16(7)); append(UInt64(3)); append(UInt64(1))
        append(UInt32(9)); append(UInt32(1)); append(UInt32(4)); append(UInt8(1)); append(UInt32(1))
        string16("file:a"); string16(""); append(UInt8(Wire.TaskReview.Kind.file.rawValue)); append(UInt32(0)); append(UInt8(1)); append(UInt16(0))
        var framed = Data([OP_GUI_TASK_REVIEW])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { framed.append(contentsOf: $0) }
        framed.append(payload)

        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1, [.guiWindowContent(data: try windowContent(anchor: 0))]), to: dispatcher, coreOnly: framed)
        let review = try #require(gui.taskReviewPaneState.panes.first?.document)
        #expect(review.windowID == 7 && review.generation == 3)
        #expect(review.nodes.keys.sorted() == [0])
        #expect(review.closedGroups.isEmpty)
        #expect(review.selectedLine == nil && review.selectedFileID == nil)
    }

    @Test("Metadata retains resident nodes and folds read committed visual ranks, not the list index")
    func residentRows() throws {
        let original = try #require(Wire.TaskReviewDocument(update: update(), previous: nil))
        let folded = try #require(Wire.TaskReviewDocument(update: update(offer: 102, selected: nil, closed: [0], replace: false), previous: original))
        #expect(folded.nodes == original.nodes)
        #expect(folded.pinned.map(\.line) == [0xFFFFFFF0, 0xFFFFFFF1])
        #expect(folded.selectedLine == nil)
        #expect(Wire.TaskReviewDocument(update: update(generation: 2, replace: false), previous: original) == nil)
        let hidden = try #require(HiddenRowRanges(ranges: [(startRow: 1, rowCount: 1)]))
        let content = try committed(windowContent(anchor: 0, hidden: hidden, resident: true))
        let pane = TaskReviewPane(document: folded, content: content)
        #expect(pane.bodyRows(capacity: 2).map { $0.node.line } == [0, 2])
        #expect(pane.bodyRows(capacity: 2).map(\.viewportRow) == [0, 1])
        let scrolled = TaskReviewPane(document: folded, content: try committed(try windowContent(anchor: 2, hidden: hidden, resident: true)))
        #expect(scrolled.bodyRows(capacity: 2).map { $0.node.line } == [2])
        #expect(scrolled.bodyRows(capacity: 2).first?.viewportRow == 0)
        #expect(pane.selectedFileID == "file:a")
    }

    @Test("Native fitting reserves header and toolbar once, independent of editor pitch")
    func fitAndRanges() throws {
        #expect(TaskReviewFit.rowPitch == 28)
        let fit = TaskReviewFit(size: CGSize(width: 272, height: 141), headerRows: 2, columnWidth: 8)
        #expect(fit.columns == 30)
        #expect(fit.rows == 3)
        #expect(TaskReviewFit(size: CGSize(width: 272, height: 139), headerRows: 2, columnWidth: 8).rows == 2)
        #expect(TaskReviewFit(size: CGSize(width: 360, height: 420), pinnedHeight: 168, columnWidth: 8).rows == 9)
        let row = TaskReviewBodyRow(node: update().nodes[2], logicalText: "aé中", viewportRow: 0)
        #expect(row.byteRange(columns: 1..<2) == 1..<3)
        #expect(row.byteRange(columns: 2..<4) == 3..<6)
    }

    @Test("A Review pane on the last grid row or column reaches the surface edge at the spaced row pitch",
          arguments: [
              // #5308: the old bottom drawer, rows 23 to 32 across all 150 columns.
              (GUICellRect(row: 23, col: 0, width: 150, height: 10), true),
              // The sidebar beside the file: column 0, from the top row down to the modeline.
              (GUICellRect(row: 0, col: 0, width: 60, height: 33), false),
          ])
    func lastRowAndColumnReachSurfaceEdge(rect: GUICellRect, lastColumn: Bool) throws {
        // A 150 x 33 grid at line spacing 1.2. Projecting the cell rect at the unspaced cell height left a pane
        // rows short of the modeline, and the fitted grid's width left it columns short of the right edge.
        let placement = ConversationPaneGeometry(cellWidth: 7.8, rowPitch: 19.2, columns: 150, rows: 33,
                                                 verticalSeparators: [.init(col: 60, startRow: 0, endRow: 32)])
        let viewport = CGSize(width: 1200, height: 633.5)
        let document = try #require(Wire.TaskReviewDocument(update: update(), previous: nil))
        let pane = TaskReviewPane(document: document, content: try committed(try windowContent(anchor: 0, rect: rect)))

        let frame = try #require(pane.frame(in: placement, viewport: viewport, displayScale: 2))

        #expect(frame.minX == 0)
        #expect(frame.minY == CGFloat(rect.row) * 19.2)
        #expect(frame.maxX == (lastColumn ? viewport.width : CGFloat(rect.width) * 7.8))
        #expect(abs(frame.maxY - viewport.height) < 0.001)
    }

    @Test("Uncommitted and rejected Review replacements do not leak into the mounted pane")
    func atomicCommit() throws {
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        let content = try windowContent(anchor: 0)
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1, [.guiWindowContent(data: content)]), to: dispatcher,
            coreOnly: CoreFrameHarness.taskReview(update())
        )
        let committed = try #require(gui.taskReviewPaneState.panes.first)
        #expect(committed.document.offer == 101)
        #expect(committed.content.renderIdentity == dispatcher.committedEditorSnapshot?.content(for: 7)?.renderIdentity)
        #expect(dispatcher.committedEditorSnapshot?.surface(for: 7)?.review?.offer == 101)

        // A frame that sends only review metadata publishes it on the committed window in that same frame, keeping the node index.
        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
            coreOnly: CoreFrameHarness.taskReview(update(offer: 202, replace: false))
        )
        let moved = try #require(gui.taskReviewPaneState.panes.first)
        #expect(moved.document.offer == 202)
        #expect(moved.document.nodes == committed.document.nodes)
        #expect(moved.content.renderIdentity == committed.content.renderIdentity)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 2)
        #expect(dispatcher.committedEditorSnapshot?.surface(for: 7)?.review?.offer == 202)

        // An incomplete theme makes the core refuse the frame, so it never publishes.
        harness.send(
            CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher,
            coreOnly: CoreFrameHarness.taskReview(update(offer: 303, replace: false)), theme: CoreFrameHarness.theme([])
        )
        #expect(gui.taskReviewPaneState.panes.first?.document.offer == 202)

        // A close removes the pane; a review whose window the frame does not hold is committed but shows on no pane.
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 4, [.guiWindowContent(data: content)]), to: dispatcher,
            coreOnly: CoreFrameHarness.closedTaskReview
        )
        #expect(gui.taskReviewPaneState.panes.isEmpty)
        let elsewhere = Wire.TaskReview(windowID: 9, generation: 1, offer: 1, selectedLine: nil, closedGroups: [], replaceNodes: true, nodes: [])
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 5, [.guiWindowContent(data: content)]), to: dispatcher,
            coreOnly: CoreFrameHarness.taskReview(elsewhere)
        )
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 5)
        #expect(gui.taskReviewPaneState.panes.isEmpty)
    }

    @Test("A review-only frame republishes the panes without the prior frame's presentation target, and keeps the window's text presentation")
    func reviewOnlyFrameDropsPresentationMetadata() throws {
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        let target = PresentationTarget(token: 41, windowID: 7, applicationRevision: 7, focusRequired: true)
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1, [
                .guiWindowContent(data: try windowContent(anchor: 0)),
                .presentationTarget(target),
                .guiTextPresentation(windowID: 7, presentationID: 39),
            ]),
            to: dispatcher, coreOnly: CoreFrameHarness.taskReview(update())
        )
        #expect(dispatcher.committedEditorSnapshot?.metadata.presentationTarget == target)
        #expect(dispatcher.committedEditorSnapshot?.metadata.textPresentations == [7: 39])

        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher,
            coreOnly: CoreFrameHarness.taskReview(update(offer: 202, replace: false))
        )
        let republished = try #require(dispatcher.committedEditorSnapshot)
        #expect(republished.frameSeq == 2)
        #expect(republished.surface(for: 7)?.review?.offer == 202)
        #expect(republished.metadata.presentationTarget == nil)
        // The core keeps a window's text presentation until the next one names it.
        #expect(republished.metadata.textPresentations == [7: 39])
    }

    @Test("A fresh review selection cannot acquire an old draw witness, including the keep-all toolbar")
    func staleDraw() throws {
        let state = TaskReviewPaneState()
        let content = try committed(windowContent(anchor: 0))
        let old = try #require(Wire.TaskReviewDocument(update: update(), previous: nil))
        state.publish([TaskReviewPane(document: old, content: content)])
        let witness = try #require(state.presentation(for: 7))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let header = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 24))
        let selected = NSView(frame: CGRect(x: 0, y: 30, width: 100, height: 24))
        window.contentView?.addSubview(header)
        window.contentView?.addSubview(selected)
        let beforeDraw = ProcessInfo.processInfo.systemUptime - 1
        witness.header.keyboardPresentationDidDraw(101, in: window, probe: header, epoch: witness.header.keyboardPresentationEpoch)
        witness.selection.keyboardPresentationDidDraw(101, in: window, probe: selected, epoch: witness.selection.keyboardPresentationEpoch)
        #expect(state.presentedDecision(windowID: 7, intent: .keep, in: window, receivedAt: beforeDraw) == nil)
        #expect(state.presentedDecision(windowID: 7, intent: .keep, in: window, receivedAt: ProcessInfo.processInfo.systemUptime)?.offer == 101)
        let next = try #require(Wire.TaskReviewDocument(update: update(offer: 202, selected: nil, replace: false), previous: old))
        state.publish([TaskReviewPane(document: next, content: content)])
        #expect(state.presentedDecision(windowID: 7, intent: .keepAll, in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == nil)
        witness.header.keyboardPresentationDidDraw(202, in: window, probe: header, epoch: witness.header.keyboardPresentationEpoch)
        #expect(state.presentedDecision(windowID: 7, intent: .reject, in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == nil)
        #expect(state.presentedDecision(windowID: 7, intent: .keepAll, in: window, receivedAt: ProcessInfo.processInfo.systemUptime)?.offer == 202)
        state.publish([])
        #expect(state.presentedDecision(windowID: 7, intent: .keepAll, in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == nil)
    }

    @Test("Review pointer commands require the painted selection or bulk control and retain their captured offer")
    func pointerDraw() throws {
        let state = TaskReviewPaneState()
        var sent: [TaskReviewPaneView.Action] = []
        func view(_ pane: TaskReviewPane) -> TaskReviewPaneView {
            TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors()) { sent.append($0) }
        }
        let content = try committed(windowContent(anchor: 0, resident: true))
        let original = try #require(Wire.TaskReviewDocument(update: update(), previous: nil))
        let first = TaskReviewPane(document: original, content: content)
        state.publish([first])
        let firstView = view(first)
        let toolbar = try #require(original.nodes[0xFFFFFFF1])
        let witness = try #require(state.presentation(for: 7))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let header = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 24))
        let selected = NSView(frame: CGRect(x: 0, y: 30, width: 100, height: 24))
        window.contentView?.addSubview(header)
        window.contentView?.addSubview(selected)
        witness.header.keyboardPresentationDidDraw(101, in: window, probe: header, epoch: witness.header.keyboardPresentationEpoch)
        witness.selection.keyboardPresentationDidDraw(101, in: window, probe: selected, epoch: witness.selection.keyboardPresentationEpoch)

        firstView.press(toolbar, index: 0)
        #expect(sent == [.intent(windowID: 7, generation: 1, offer: 101, intent: .field(line: toolbar.line, index: 0))])
        sent.removeAll()

        // Wheel away without changing the selection or offer. Even a delayed
        // activation of the old toolbar control must not decide the hidden row.
        let scrolled = TaskReviewPane(document: original, content: try committed(try windowContent(anchor: 2, resident: true)))
        state.publish([scrolled])
        selected.removeFromSuperview()
        #expect(scrolled.bodyRows(capacity: 3).map(\.node.line) == [2])
        view(scrolled).press(toolbar, index: 0)
        firstView.press(toolbar, index: 1)
        #expect(sent.isEmpty)
        view(scrolled).press(toolbar, index: 2)
        #expect(sent == [.intent(windowID: 7, generation: 1, offer: 101, intent: .field(line: toolbar.line, index: 2))])
        sent.removeAll()
        header.removeFromSuperview()
        view(scrolled).press(toolbar, index: 2)
        #expect(sent.isEmpty)

        // A replacement in the same window and at the same logical row cannot
        // acquire the old mouse-down. The new offer needs its own receipt.
        let replacement = try #require(Wire.TaskReviewDocument(update: update(generation: 2, offer: 202), previous: original))
        let next = TaskReviewPane(document: replacement, content: content)
        state.publish([next])
        let nextView = view(next)
        let nextToolbar = try #require(replacement.nodes[toolbar.line])
        nextView.press(nextToolbar, index: 0)
        nextView.press(nextToolbar, index: 2)
        #expect(sent.isEmpty)
        window.contentView?.addSubview(header)
        window.contentView?.addSubview(selected)
        witness.header.keyboardPresentationDidDraw(202, in: window, probe: header, epoch: witness.header.keyboardPresentationEpoch)
        witness.selection.keyboardPresentationDidDraw(202, in: window, probe: selected, epoch: witness.selection.keyboardPresentationEpoch)
        firstView.press(toolbar, index: 0)
        firstView.press(toolbar, index: 2)
        #expect(sent.isEmpty)
        nextView.press(nextToolbar, index: 1)
        nextView.press(nextToolbar, index: 2)
        #expect(sent == [
            .intent(windowID: 7, generation: 2, offer: 202, intent: .field(line: toolbar.line, index: 1)),
            .intent(windowID: 7, generation: 2, offer: 202, intent: .field(line: toolbar.line, index: 2))
        ])
    }

    @Test("The mounted Review repaints the witness when a decision replaces the selected row at the same line")
    func replacementSelectionDraw() async throws {
        let state = TaskReviewPaneState()
        let content = try committed(windowContent(anchor: 0, resident: true))
        let original = try #require(Wire.TaskReviewDocument(update: update(), previous: nil))
        let next = try #require(Wire.TaskReviewDocument(
            update: update(generation: 2, offer: 202, changeID: "change:b"),
            previous: original
        ))
        state.publish([TaskReviewPane(document: original, content: content)])

        let host = NSHostingView(rootView: MountedReview(state: state))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 350, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        func awaitDraw(_ offer: UInt64) async throws {
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if state.presentedDecision(windowID: 7, intent: .reject, in: window,
                                           receivedAt: ProcessInfo.processInfo.systemUptime)?.offer == offer { return }
                await Task.yield()
            }
            try #require(state.presentedDecision(windowID: 7, intent: .reject, in: window,
                                                  receivedAt: ProcessInfo.processInfo.systemUptime)?.offer == offer)
        }

        try await awaitDraw(101)
        let beforeReplacement = ProcessInfo.processInfo.systemUptime
        state.publish([TaskReviewPane(document: next, content: content)])
        #expect(state.presentedDecision(windowID: 7, intent: .reject, in: window, receivedAt: beforeReplacement) == nil)

        try await awaitDraw(202)
        let reject = try #require(next.nodes[0xFFFFFFF1]?.fields[1])
        #expect(state.admitsPointer(document: next, field: reject))
        #expect(!state.admitsPointer(document: original, field: reject))
        #expect(state.presentedDecision(windowID: 7, intent: .reject, in: window, receivedAt: beforeReplacement) == nil)
    }

    @Test("Empty Review shows both next steps and follows the committed resident cursor at the 1440 and 480 storyboard pane sizes",
          arguments: [CGFloat(1432.5), 477.5])
    func emptyActionsDraw(width: CGFloat) async throws {
        let gui = GUIState()
        let state = gui.taskReviewPaneState
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        let recorder = AnatomyPartRecorder()
        func action(_ line: UInt32, key: String, label: String, primary: Bool) -> Node {
            Node(id: "empty-\(line)", parentID: "", kind: .emptyAction, line: line, flags: 0, fields: [
                Field(role: primary ? .primaryKey : .key, state: 0, action: 3,
                      firstByte: 0, lastByte: UInt32(key.utf8.count), text: key),
                Field(role: primary ? .primaryAction : .action, state: 0, action: 3,
                      firstByte: UInt32(key.utf8.count), lastByte: UInt32(key.utf8.count + label.utf8.count), text: label)
            ])
        }
        let show = action(3, key: "SPC a l", label: " Show agents", primary: true)
        let create = action(4, key: "SPC a t", label: " New background agent", primary: false)
        let why = "Minga’s changes appear here when an agent finishes or asks you to look."
        let nodes = [
            Node(id: "header", parentID: "", kind: .header, line: 0xFFFFFFF0, flags: 0, fields: [
                Field(role: .title, state: 0, action: 0, firstByte: 0, lastByte: 14, text: "*minga-review*"),
                Field(role: .meta, state: 0, action: 0, firstByte: 14, lastByte: 25, text: " · SPC a r")
            ]),
            Node(id: "actions", parentID: "", kind: .actions, line: 0xFFFFFFF1, flags: 0, fields: [
                Field(role: .key, state: 0, action: 3, firstByte: 0, lastByte: 1, text: "q"),
                Field(role: .action, state: 0, action: 3, firstByte: 1, lastByte: 7, text: " Close")
            ]),
            Node(id: "title", parentID: "", kind: .outcome, line: 0, flags: 0, fields: [
                Field(role: .plain, state: 0, action: 0, firstByte: 0, lastByte: 2, text: "  "),
                Field(role: .title, state: 0, action: 0, firstByte: 2, lastByte: 20, text: "Nothing to review.")
            ]),
            Node(id: "why", parentID: "", kind: .outcome, line: 1, flags: 0, fields: [
                Field(role: .plain, state: 0, action: 0, firstByte: 0, lastByte: 2, text: "  "),
                Field(role: .meta, state: 0, action: 0, firstByte: 2, lastByte: 2 + UInt32(why.utf8.count), text: why)
            ]),
            Node(id: "blank", parentID: "", kind: .outcome, line: 2, flags: 0, fields: []),
            show, create
        ]
        // Like the recorded empty Review frames, this document has a
        // nonzero offer identity despite having no selected change.
        let review = Wire.TaskReview(windowID: 7, generation: 1, offer: 101,
            selectedLine: nil, closedGroups: [], replaceNodes: true, nodes: nodes)
        let texts = ["  Nothing to review.", "  " + why, "", "SPC a l Show agents", "SPC a t New background agent"]
        let content = try windowContent(anchor: 0, resident: true, texts: texts, cursorVisible: false)
        let count = UInt32(texts.count)
        func semantics(row: UInt32, revision: UInt32, eligible: Bool = true) -> GUIResidentSemanticsUpdate {
            let keyframe = revision == 1
            return GUIResidentSemanticsUpdate(
                version: 1, mode: keyframe ? 0 : 1, windowId: 7, contentEpoch: 1,
                baseRevision: revision - 1, revision: revision, targetRowRevision: 1,
                rowCount: count, firstRowId: 1, lastRowId: UInt64(count),
                cursor: GUIResidentCursor(eligible: eligible, row: row, col: 0), cursorline: nil,
                selection: nil, tabWidth: 2, activeGuideCol: 0, guideCols: [], rowSplices: [],
                guideReplacements: keyframe ? [GUIResidentGuideReplacement(start: 0, end: count, runs: [
                    GUIResidentGuideRun(start: 0, end: count, level: 0)
                ])] : [],
                diagnostics: keyframe ? .replace([]) : .retain,
                annotations: keyframe ? .replace([]) : .retain)
        }
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1, [.guiWindowContent(data: content), .guiResidentSemantics(data: semantics(row: 3, revision: 1))]),
            to: dispatcher, coreOnly: CoreFrameHarness.taskReview(review)
        )
        let pane = try #require(state.panes.first)
        #expect(!pane.content.cursorVisible)
        var sent: [TaskReviewPaneView.Action] = []
        let view = TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors()) { sent.append($0) }
        let host = NSHostingView(rootView: MountedReview(state: state).environment(\.anatomyPartRecorder, recorder))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 180),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        func awaitSelection(_ label: String?) async throws {
            func matches() -> Bool {
                let parts = recorder.frames
                guard parts.contains(where: { $0.text == " Show agents" }),
                      parts.contains(where: { $0.text == " New background agent" }) else { return false }
                let selections = parts.filter { $0.name == "review.emptySelection" }
                guard let label else { return selections.isEmpty }
                guard let labelPart = parts.first(where: { $0.text == label }) else { return false }
                return selections.count == 1 && selections[0].frame.contains(labelPart.frame)
            }
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if matches() { return }
                await Task.yield()
            }
            try #require(matches())
        }
        try await awaitSelection(" Show agents")
        let parts = recorder.frames
        let paneFrame = try #require(parts.first { $0.name == "review.pane" }).frame
        let header = try #require(parts.first { $0.name == "review.header" }).frame
        #expect(paneFrame.height == 180)
        #expect(header.height == PaneHeaderMetrics.height)
        let selected = try #require(parts.first { $0.name == "review.emptySelection" })
        for (node, key, label) in [(show, "SPC a l", " Show agents"), (create, "SPC a t", " New background agent")] {
            let keyPart = try #require(parts.first { $0.text == key })
            let labelPart = try #require(parts.first { $0.text == label })
            #expect(keyPart.frame.width > 0 && labelPart.frame.width > 0)
            #expect(paneFrame.contains(keyPart.frame) && paneFrame.contains(labelPart.frame))
            #expect(labelPart.frame.minY >= header.maxY && abs(keyPart.frame.midY - labelPart.frame.midY) < 2)
            #expect(selected.frame.contains(labelPart.frame) == (node.id == show.id))
            view.press(node, index: 0)
        }
        #expect(sent.filter { if case .intent(_, _, _, .field) = $0 { return true }; return false } == [
            .intent(windowID: 7, generation: 1, offer: review.offer, intent: .field(line: 3, index: 0)),
            .intent(windowID: 7, generation: 1, offer: review.offer, intent: .field(line: 4, index: 0))
        ])

        // A cursor-only A9 commit changes neither the document nor its row
        // store. The mounted pane must still move its selection to New task.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1, [.guiResidentSemantics(data: semantics(row: 4, revision: 2))]), to: dispatcher)
        try await awaitSelection(" New background agent")
        #expect(state.panes.first?.content.renderIdentity == pane.content.renderIdentity)

        // Hiding the committed cursor cannot restore the primary action's tint.
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2, [.guiResidentSemantics(data: semantics(row: 4, revision: 3, eligible: false))]), to: dispatcher)
        try await awaitSelection(nil)
    }

    @Test("The native Review toolbar retains labeled decisions and Hide diff beside source",
          arguments: [CGFloat(460), 234])
    func compactDecisionsDraw(width: CGFloat) throws {
        let recorder = AnatomyPartRecorder()
        let original = update()
        var fields: [Field] = []
        var offset: UInt32 = 0
        let pairs: [(String, String, Wire.TaskReview.Role, UInt8)] = [
            ("y", " Keep", .keepKey, 4), ("n", " Reject", .rejectKey, 4),
            ("=", " Hide diff", .key, 4), ("Y", " Keep all", .key, 3),
            ("]h", " Next", .key, 3), ("↩", " Go to", .key, 4), ("q", " Close", .key, 3)
        ]
        for (key, label, role, command) in pairs {
            for (text, fieldRole) in [(key, role), (label, Wire.TaskReview.Role.action)] {
                let end = offset + UInt32(text.utf8.count)
                fields.append(Field(role: fieldRole, state: 0, action: command, firstByte: offset, lastByte: end, text: text))
                offset = end
            }
        }
        let actions = Node(id: "actions", parentID: "", kind: .actions, line: 0xFFFFFFF1, flags: 0, fields: fields)
        let document = try #require(Wire.TaskReviewDocument(update: .init(windowID: 7, generation: 1, offer: 101,
            selectedLine: 1, closedGroups: [], replaceNodes: true,
            nodes: original.nodes.map { $0.kind == .actions ? actions : $0 }), previous: nil))
        let state = TaskReviewPaneState()
        let pane = TaskReviewPane(document: document, content: try committed(try windowContent(anchor: 0, resident: true)))
        state.publish([pane])
        let host = NSHostingView(rootView: TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors(), sendAction: nil)
            .environment(\.anatomyPartRecorder, recorder))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        for (key, label) in [("y", " Keep"), ("n", " Reject"), ("=", " Hide diff")] {
            let keyPart = try #require(recorder.frames.first { $0.name == "review.hintKey" && $0.text == key })
            let labelPart = try #require(recorder.frames.first { $0.name == "review.hintLabel" && $0.text == label })
            let font = NSFont.systemFont(ofSize: Typography.Step.body.rawValue)
            let textWidth = (label.trimmingCharacters(in: .whitespaces) as NSString).size(withAttributes: [.font: font]).width
            #expect(labelPart.frame.width >= textWidth - 1)
            #expect(keyPart.frame.minX >= 0 && labelPart.frame.maxX <= width)
            #expect(abs(keyPart.frame.midY - labelPart.frame.midY) < 2)
        }
    }

    @Test("Direction A header rail (32pt), pinned Task Summary card, plain inline keys, middle path, and grouped diff render cleanly")
    func directionASummaryAndDiffDraw() async throws {
        let recorder = AnatomyPartRecorder()

        let nodes: [Node] = [
            Node(id: "header", parentID: "", kind: .header, line: 0xFFFFFFF0, flags: 0, fields: [
                Field(role: .title, state: 0, action: 0, firstByte: 0, lastByte: 14, text: "*minga-review*")
            ]),
            Node(id: "actions", parentID: "", kind: .actions, line: 0xFFFFFFF1, flags: 0, fields: [
                Field(role: .keepKey, state: 0, action: 4, firstByte: 0, lastByte: 1, text: "y"),
                Field(role: .action, state: 0, action: 4, firstByte: 1, lastByte: 6, text: " Keep"),
                Field(role: .rejectKey, state: 0, action: 4, firstByte: 6, lastByte: 7, text: "n"),
                Field(role: .action, state: 0, action: 4, firstByte: 7, lastByte: 14, text: " Reject"),
                Field(role: .key, state: 0, action: 4, firstByte: 14, lastByte: 15, text: "="),
                Field(role: .action, state: 0, action: 4, firstByte: 15, lastByte: 25, text: " Hide diff"),
                Field(role: .key, state: 0, action: 3, firstByte: 25, lastByte: 26, text: "Y"),
                Field(role: .action, state: 0, action: 3, firstByte: 26, lastByte: 35, text: " Keep all"),
                Field(role: .key, state: 0, action: 3, firstByte: 35, lastByte: 36, text: "q"),
                Field(role: .action, state: 0, action: 3, firstByte: 36, lastByte: 42, text: " Close")
            ]),
            Node(id: "task", parentID: "", kind: .task, line: 0xFFFFFFF3, flags: 0, fields: [
                Field(role: .state, state: 1, action: 0, firstByte: 0, lastByte: 2, text: "✓ "),
                Field(role: .title, state: 0, action: 0, firstByte: 2, lastByte: 26, text: "Clarify plan limit error")
            ]),
            Node(id: "summary", parentID: "task", kind: .summary, line: 0xFFFFFFF4, flags: 0, fields: [
                Field(role: .meta, state: 0, action: 0, firstByte: 0, lastByte: 25, text: "  Done just now · 2 files"),
                Field(role: .addition, state: 0, action: 0, firstByte: 25, lastByte: 28, text: "+12"),
                Field(role: .removal, state: 0, action: 0, firstByte: 28, lastByte: 31, text: " −4"),
                Field(role: .meta, state: 0, action: 0, firstByte: 31, lastByte: 52, text: " · 1 of 3 changes kept"),
                Field(role: .meta, state: 0, action: 0, firstByte: 52, lastByte: 65, text: " · 1 rejected")
            ]),
            Node(id: "sec:unrev", parentID: "task", kind: .section, line: 0, flags: 0, fields: [
                Field(role: .section, state: 0, action: 0, firstByte: 0, lastByte: 22, text: "Unreviewed · 1 change")
            ]),
            Node(id: "file:a", parentID: "sec:unrev", kind: .file, line: 1, flags: 1, fields: [
                Field(role: .connector, state: 0, action: 2, firstByte: 0, lastByte: 3, text: "└─ "),
                Field(role: .file, state: 0, action: 1, firstByte: 3, lastByte: 38, text: "lib/minga_editor/agent/very_long_file.ex")
            ]),
            Node(id: "change:a", parentID: "file:a", kind: .change, line: 2, flags: 0, fields: [
                Field(role: .position, state: 0, action: 1, firstByte: 0, lastByte: 5, text: "L42: "),
                Field(role: .meta, state: 0, action: 1, firstByte: 5, lastByte: 24, text: "replaced 1 line with 2")
            ]),
            Node(id: "diff:0", parentID: "change:a", kind: .diff, line: 3, flags: 0, fields: [
                Field(role: .removed, state: 0, action: 0, firstByte: 0, lastByte: 2, text: "- "),
                Field(role: .diffCode, state: 0, action: 0, firstByte: 2, lastByte: 12, text: "old_line()")
            ]),
            Node(id: "diff:1", parentID: "change:a", kind: .diff, line: 4, flags: 0, fields: [
                Field(role: .added, state: 0, action: 0, firstByte: 0, lastByte: 2, text: "+ "),
                Field(role: .diffCode, state: 0, action: 0, firstByte: 2, lastByte: 12, text: "new_line()")
            ])
        ]

        let doc = try #require(Wire.TaskReviewDocument(update: .init(windowID: 7, generation: 1, offer: 55,
            selectedLine: 2, closedGroups: [], replaceNodes: true, nodes: nodes), previous: nil))
        #expect(doc.pinned.map(\.kind) == [.header, .actions, .task, .summary])

        let texts = [
            "Unreviewed · 1 change",
            "└─ lib/minga_editor/agent/very_long_file.ex",
            "L42: replaced 1 line with 2",
            "- old_line()",
            "+ new_line()"
        ]
        let state = TaskReviewPaneState()
        let pane = TaskReviewPane(document: doc, content: try committed(try windowContent(anchor: 0, resident: true, texts: texts)))
        state.publish([pane])
        var sent: [TaskReviewPaneView.Action] = []
        let view = TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors()) { sent.append($0) }
        let host = NSHostingView(rootView: view.environment(\.anatomyPartRecorder, recorder))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 380, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()

        let header = try #require(recorder.frames.first { $0.name == "pane.header" }).frame
        #expect(header.height == PaneHeaderMetrics.height)
        let title = try #require(recorder.frames.first { $0.name == "pane.header.title" })
        #expect(title.text == "Review")
        let taskTitle = try #require(recorder.frames.first { $0.name == "review.taskTitle" })
        #expect(taskTitle.text == "Clarify plan limit error")
        #expect(recorder.frames.contains { $0.name == "review.hintKey" && $0.text == "q" })
        #expect(recorder.frames.contains { $0.name == "review.diff" && $0.text == "new_line()" })
        _ = sent
    }

    @Test("Guided Review Tour renders Stop selector, Skip/Files pills, Xcode path breadcrumb, and unified @@ diff box")
    func guidedReviewTourRendersUnifiedDiffStop() throws {
        let nodes: [Node] = [
            Node(id: "header", parentID: "", kind: .header, line: 0xFFFFFFF0, flags: 0, fields: [
                Field(role: .title, state: 0, action: 0, firstByte: 0, lastByte: 14, text: "*minga-review*")
            ]),
            Node(id: "actions", parentID: "", kind: .actions, line: 0xFFFFFFF1, flags: 0, fields: [
                Field(role: .keepKey, state: 0, action: 4, firstByte: 0, lastByte: 1, text: "y"),
                Field(role: .primaryAction, state: 0, action: 4, firstByte: 1, lastByte: 6, text: " Keep"),
                Field(role: .rejectKey, state: 0, action: 4, firstByte: 6, lastByte: 7, text: "n"),
                Field(role: .primaryAction, state: 0, action: 4, firstByte: 7, lastByte: 14, text: " Reject"),
                Field(role: .key, state: 0, action: 3, firstByte: 14, lastByte: 15, text: "s"),
                Field(role: .action, state: 0, action: 3, firstByte: 15, lastByte: 20, text: " Skip"),
                Field(role: .key, state: 0, action: 3, firstByte: 20, lastByte: 21, text: "Y"),
                Field(role: .action, state: 0, action: 3, firstByte: 21, lastByte: 30, text: " Keep all"),
                Field(role: .key, state: 0, action: 3, firstByte: 30, lastByte: 33, text: "] F"),
                Field(role: .action, state: 0, action: 3, firstByte: 33, lastByte: 39, text: " Files"),
                Field(role: .key, state: 0, action: 3, firstByte: 39, lastByte: 40, text: "q"),
                Field(role: .action, state: 0, action: 3, firstByte: 40, lastByte: 46, text: " Close")
            ]),
            Node(id: "task", parentID: "", kind: .task, line: 0xFFFFFFF2, flags: 0, fields: [
                Field(role: .title, state: 0, action: 0, firstByte: 0, lastByte: 15, text: "Refactor router")
            ]),
            Node(id: "summary", parentID: "task", kind: .summary, line: 0xFFFFFFF3, flags: 0, fields: [
                Field(role: .current, state: 0, action: 3, firstByte: 0, lastByte: 11, text: "Stop 1 of 2"),
                Field(role: .meta, state: 0, action: 0, firstByte: 11, lastByte: 21, text: " · 2 files"),
                Field(role: .addition, state: 0, action: 0, firstByte: 21, lastByte: 24, text: "+10"),
                Field(role: .removal, state: 0, action: 0, firstByte: 24, lastByte: 28, text: " −2"),
                Field(role: .meta, state: 0, action: 0, firstByte: 28, lastByte: 49, text: " · 1 of 3 changes kept")
            ]),
            Node(id: "file:a", parentID: "pending", kind: .file, line: 0, flags: 0, fields: [
                Field(role: .file, state: 0, action: 0, firstByte: 0, lastByte: 27, text: "lib/minga_editor/router.ex"),
                Field(role: .meta, state: 0, action: 0, firstByte: 29, lastByte: 36, text: "2 hunks")
            ]),
            Node(id: "change:1", parentID: "file:a", kind: .change, line: 1, flags: 0, fields: [
                Field(role: .hunk, state: 0, action: 1, firstByte: 0, lastByte: 18, text: "@@ -10,1 +10,2 @@"),
                Field(role: .meta, state: 0, action: 1, firstByte: 20, lastByte: 34, text: "added 1 line")
            ]),
            Node(id: "diff:1", parentID: "change:1", kind: .diff, line: 2, flags: 0, fields: [
                Field(role: .added, state: 0, action: 0, firstByte: 3, lastByte: 5, text: "+ "),
                Field(role: .diffCode, state: 0, action: 0, firstByte: 5, lastByte: 19, text: "handle_tour()")
            ]),
            Node(id: "change:2", parentID: "file:a", kind: .change, line: 3, flags: 0, fields: [
                Field(role: .hunk, state: 0, action: 1, firstByte: 0, lastByte: 18, text: "@@ -40,1 +41,1 @@"),
                Field(role: .meta, state: 0, action: 1, firstByte: 20, lastByte: 40, text: "replaced 1 line with 1")
            ]),
            Node(id: "diff:2", parentID: "change:2", kind: .diff, line: 4, flags: 0, fields: [
                Field(role: .removed, state: 0, action: 0, firstByte: 3, lastByte: 5, text: "- "),
                Field(role: .diffCode, state: 0, action: 0, firstByte: 5, lastByte: 13, text: "old_fn()")
            ])
        ]
        let update = Wire.TaskReview(windowID: 7, generation: 1, offer: 55, selectedLine: 1, closedGroups: [], replaceNodes: true, nodes: nodes)
        let doc = try #require(Wire.TaskReviewDocument(update: update, previous: nil))
        let content = try committed(try windowContent(
            anchor: 0, resident: true,
            texts: ["lib/minga_editor/router.ex", "@@ -10,1 +10,2 @@", "   + handle_tour()", "@@ -40,1 +41,1 @@", "   - old_fn()"]
        ))
        let pane = TaskReviewPane(document: doc, content: content)
        let state = TaskReviewPaneState()
        state.publish([pane])
        let recorder = AnatomyPartRecorder()
        let view = TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors(), sendAction: nil)
        let host = NSHostingView(rootView: view.environment(\.anatomyPartRecorder, recorder))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 540),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()

        #expect(recorder.frames.contains { $0.name == "review.hintKey" && $0.text == "s" })
        #expect(recorder.frames.contains { $0.name == "review.hintKey" && $0.text == "] F" })
        #expect(recorder.frames.contains { $0.name == "review.path" && $0.text == "lib/minga_editor/router.ex" })
        #expect(recorder.frames.contains { $0.name == "review.change" && $0.text == "@@ -10,1 +10,2 @@" })
        #expect(recorder.frames.contains { $0.name == "review.change" && $0.text == "@@ -40,1 +41,1 @@" })
        #expect(recorder.frames.contains { $0.name == "review.current" && $0.text == "current" })
        #expect(recorder.frames.contains { $0.name == "review.diff" && $0.text == "handle_tour()" })
        #expect(recorder.frames.contains { $0.name == "review.diff" && $0.text == "old_fn()" })
    }

    private struct MountedReview: View {
        let state: TaskReviewPaneState
        var body: some View {
            if let pane = state.panes.first {
                TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors(), sendAction: nil)
            }
        }
    }

    private func update(generation: UInt64 = 1, offer: UInt64 = 101, selected: UInt32? = 1,
                        closed: Set<UInt32> = [], replace: Bool = true, changeID: String = "change:a") -> Wire.TaskReview {
        let nodes = [
            Node(id: "header", parentID: "", kind: .header, line: 0xFFFFFFF0, flags: 0, fields: []),
            Node(id: "actions", parentID: "", kind: .actions, line: 0xFFFFFFF1, flags: 0, fields: [
                Field(role: .keepKey, state: 0, action: 4, firstByte: 0, lastByte: 1, text: "y"),
                Field(role: .rejectKey, state: 0, action: 4, firstByte: 1, lastByte: 2, text: "n"),
                Field(role: .key, state: 0, action: 3, firstByte: 2, lastByte: 3, text: "Y")
            ]),
            Node(id: "file:a", parentID: "pending", kind: .file, line: 0, flags: 1, fields: [.init(role: .file, state: 0, action: 1, firstByte: 0, lastByte: 6, text: "aé中")]),
            Node(id: changeID, parentID: "file:a", kind: .change, line: 1, flags: 0, fields: []),
            Node(id: "file:b", parentID: "pending", kind: .file, line: 2, flags: 1, fields: [])
        ]
        return .init(windowID: 7, generation: generation, offer: offer, selectedLine: selected,
                     closedGroups: closed, replaceNodes: replace, nodes: replace ? nodes : [])
    }

    private func windowContent(anchor: UInt32, hidden: HiddenRowRanges = .empty, resident: Bool = false,
                               texts: [String] = ["aé中", "@@ 1", "lib/b.ex"],
                               cursorVisible: Bool = true,
                               rect: GUICellRect = GUICellRect(row: 0, col: 0, width: 30, height: 12)) throws -> GUIWindowContent {
        let count = UInt32(texts.count)
        let geometry = GUIPaneGeometry(windowId: 7, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: .init(row: rect.row, col: rect.col, width: 0, height: rect.height), clipRect: rect,
            viewport: .init(top: anchor, left: 0, rows: UInt16(count), cols: 30, totalLines: count, visualRowOffset: 0, totalVisualRows: count),
            gutterMetrics: .init(lineNumberWidth: 0, signColWidth: 0), hitRegions: [])
        let scroll = GUIScrollPresentation(windowId: 7, resetRequired: false, anchorTop: anchor, anchorLeft: 0,
            anchorVisualRowOffset: 0, visibleStartLine: anchor, visibleEndLine: count, overscanStartLine: 0,
            overscanEndLine: count, contentEpoch: 1, layoutGeneration: 1)
        let rows = texts.enumerated().map { index, text in
            GUIVisualRow(kind: .normal, rowId: UInt64(index + 1), bufLine: UInt32(index), contentHash: UInt32(index), text: text, spans: [])
        }
        return GUIWindowContent(windowId: 7, fullRefresh: true, contentEpoch: 1, cursorVisible: cursorVisible,
            cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rowStoreMode: resident ? .resident : .windowed, rows: rows,
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry, scrollPresentation: scroll, hiddenRows: hidden)
    }

    @Test("ReviewSummaryData keeps unknown, unavailable, and failed verification distinct from settled completion")
    func summaryTruthfulnessAndVerification() throws {
        let taskUnknown = Node(id: "task", parentID: "", kind: .task, line: 0xFFFFFFF2, flags: 0, fields: [
            Field(role: .title, state: 0, action: 0, firstByte: 0, lastByte: 8, text: "Fix bug")
        ])
        let summaryAllDecided = Node(id: "summary", parentID: "task", kind: .summary, line: 0xFFFFFFF3, flags: 0, fields: [
            Field(role: .meta, state: 0, action: 0, firstByte: 0, lastByte: 20, text: " · 2 of 2 changes kept")
        ])
        let verificationFailedNode = Node(id: "ver", parentID: "task", kind: .summary, line: 0xFFFFFFF4, flags: 0, fields: [
            Field(role: .state, state: 5, action: 0, firstByte: 0, lastByte: 2, text: "! "),
            Field(role: .current, state: 0, action: 0, firstByte: 2, lastByte: 30, text: "Verification failed · exit 1"),
            Field(role: .meta, state: 0, action: 0, firstByte: 30, lastByte: 41, text: " · mix test"),
            Field(role: .key, state: 0, action: 3, firstByte: 43, lastByte: 44, text: "v"),
            Field(role: .action, state: 0, action: 3, firstByte: 44, lastByte: 56, text: " View output")
        ])
        let unavailableSection = Node(id: "unavail", parentID: "task", kind: .section, line: 0, flags: 0, fields: [
            Field(role: .section, state: 0, action: 0, firstByte: 0, lastByte: 28, text: "History unavailable · 1 file")
        ])

        #expect(ReviewSummaryData.isVerificationNode(verificationFailedNode))
        #expect(!ReviewSummaryData.isVerificationNode(summaryAllDecided))
        #expect(ReviewSummaryData.isUnavailableNode(unavailableSection))

        let unknownData = try #require(ReviewSummaryData(taskNode: taskUnknown, summaryNode: summaryAllDecided))
        #expect(unknownData.state == nil)
        #expect(unknownData.allSettled)

        let unavailableData = try #require(ReviewSummaryData(taskNode: taskUnknown, summaryNode: summaryAllDecided, hasUnavailable: true))
        #expect(!unavailableData.allSettled)

        let failedData = try #require(ReviewSummaryData(taskNode: taskUnknown, summaryNode: summaryAllDecided, verificationNode: verificationFailedNode))
        #expect(failedData.verificationFailed)
        #expect(!failedData.allSettled)
        #expect(failedData.verification?.label == "Verification failed · exit 1")
        #expect(failedData.verification?.summary == "mix test")
        #expect(failedData.verification?.keyText == "v")
        #expect(failedData.verification?.actionIndex == 4)
        #expect(!ReviewSummaryData.shouldShowCard(unknownData, isEmptyReview: true))
        #expect(ReviewSummaryData.shouldShowCard(failedData, isEmptyReview: true))
        #expect(ReviewSummaryData.shouldShowCard(unknownData, isEmptyReview: false))
        #expect(!ReviewSummaryData.shouldShowCard(nil, isEmptyReview: false))
    }
}
