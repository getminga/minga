import MingaCore
import AppKit
import Foundation
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

@Suite("Agent queue")
@MainActor
struct AgentQueueTests {
    @Test("The admitted queue retains all 32 rows and the exact selected and removed identities")
    func retainedSelection() throws {
        let queue = try visibleQueue(in: queueCommand())
        #expect(queue.focused)
        #expect(queue.origin == .init(workspaceID: 0x12345678, recordID: "récord"))
        #expect(queue.title == "*minga-queue*")
        #expect(queue.summary == "32 queued")
        #expect(queue.removedNote == "Removed, not sent.")
        #expect(queue.pending.count == 32)
        #expect(queue.selectedRow?.identity == .init(id: 32, revision: 0x0102030405060708))
        #expect(queue.selectedRow?.kind == .followUp)
        #expect(queue.selectedRow?.label == "32")
        #expect(queue.selectedRow?.preview == "Preview 32 🧩")
        #expect(queue.selectedRow?.attachmentCount == 2)
        #expect(queue.selectedRow?.moreLines == 12)
        #expect(queue.selectedRow?.sendNow == true)
        #expect(queue.selectedRow?.attachments == ["file 0.ex", "file 1.ex"])
        #expect(queue.pending.first?.sendNow == false)
        #expect(queue.removed.map(\.id) == [51, 52])
        #expect(queue.hints == [.init(action: .pasteBefore, key: "P", label: "before")])
        #expect(queue.empty == nil)
    }

    @Test("Queue show and hide are strict command windows, including when embedded in a packet")
    func commandBoundaries() throws {
        let hide = framed([0])
        let show = queueCommand()
        // The last queue command in a frame is the one it commits.
        #expect(try committedQueue(hide + show + hide) == nil)
        #expect(try committedQueue(hide + hide + show) != nil)
        // The core refuses a queue command that is not exactly one well-formed window, so the frame never publishes.
        for malformed in [
            framed([0, 0]), framed([2]), framed(Array(show.dropFirst(5).dropLast())) + hide,
            framed(Array(show.dropFirst(5)) + [0]), queueCommand(rowRevision: 0),
        ] {
            let gui = GUIState()
            let harness = CoreFrameHarness()
            let dispatcher = harness.makeDispatcher(guiState: gui)
            harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: show)
            harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: malformed)
            #expect(gui.agentQueueState.snapshot?.pending.count == 32)
        }

        let empty = try visibleQueue(in: queueCommand(empty: true))
        #expect(empty.selectedRow == nil)
        #expect(empty.empty?.title == "Nothing queued.")
        let action = try #require(empty.empty?.actions.first)
        #expect(action.key == "↩")
        #expect(empty.request(forEmptyAction: action) == AgentQueueRequest(action: .composer, origin: empty.origin))
    }

    @Test("Staged queue and focus update atomically and hide clears the last-good snapshot")
    func commitVisibility() throws {
        let gui = GUIState()
        let policy = EditorFocusPolicy(editorView: NSView(), focusOwnerState: gui.focusOwnerState)
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui, applicationEffectSink: { effect in
            if case .focusOwnerChanged(let owner) = effect { policy.focusOwnerDidChange(owner) }
        })
        let queue = try visibleQueue(in: queueCommand())
        // The shared Rust core owns gui_focus_owner and the queue, so both go to it as bytes.
        let focus = Data([OP_GUI_FOCUS_OWNER, 0, 10, 0, 15, 0, 0, 0, 1, 0, 0, 0, 7])
        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher,
            coreOnly: focus + queueCommand(empty: true) + queueCommand()
        )
        #expect(gui.editorInput.agentQueueState.snapshot == queue)
        #expect(gui.focusOwnerState.decodedOwner?.ownsAgentQueue == true)
        #expect(gui.focusOwnerState.decodedOwner?.responderKind == .editorView)

        // An incomplete theme refuses the frame, so it never publishes.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: framed([0]), theme: CoreFrameHarness.theme([]))
        #expect(gui.agentQueueState.snapshot == queue)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 3), to: dispatcher, coreOnly: framed([0]))
        #expect(gui.agentQueueState.snapshot == nil)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 4), to: dispatcher, coreOnly: queueCommand())
        #expect(gui.agentQueueState.snapshot == queue)
        gui.resetProtocolConnection()
        #expect(gui.agentQueueState.snapshot == nil)
    }

    @Test("A queued message whose text is not UTF-8 still shows, with U+FFFD where each invalid byte was")
    func displayTextThatIsNotUTF8() throws {
        // The BEAM's gui_agent_queue.messages golden sends a removed row like this one.
        let queue = try visibleQueue(in: queueCommand(removedPreview: Array("bad ".utf8) + [0xFF, 0xFE] + Array(" text ".utf8) + [0xC0]))
        let shown = "bad \u{FFFD}\u{FFFD} text \u{FFFD}"
        #expect(queue.removed.first?.preview == shown)
        #expect(queue.origin.recordID == "récord")
        let view = AgentQueueView(queue: queue, maximumHeight: 260, sendAction: { _ in })
            .environment(\.themeColors, PreviewFixtures.theme())
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(texts.contains { $0.contains(shown) })
    }

    @Test("Row, paste, close and empty controls send only their displayed identities over 0x76")
    func displayedActionBytes() throws {
        let state = AgentQueueState()
        state.update(try visibleQueue(in: queueCommand()))
        let drawn = try #require(state.snapshot)
        let row = try #require(drawn.pending.first)
        let select = drawn.select(row)
        let paste = try #require(drawn.request(for: .pasteBefore))
        let close = try #require(drawn.request(for: .close))
        state.update(try visibleQueue(in: queueCommand(empty: true)))
        let empty = try #require(state.snapshot)
        let action = try #require(empty.empty?.actions.first)
        let composer = try #require(empty.request(forEmptyAction: action))
        // A row's own icons act on that row; send now only where the row offers it.
        let waiting = try #require(drawn.selectedRow)
        #expect(drawn.request(for: .sendNow, row: waiting) == AgentQueueRequest(action: .sendNow, origin: drawn.origin, row: waiting.identity))
        #expect(drawn.request(for: .sendNow, row: row) == nil)
        #expect(drawn.request(for: .remove, row: row) == AgentQueueRequest(action: .remove, origin: drawn.origin, row: row.identity))
        #expect(empty.request(for: .remove) == nil)
        #expect(empty.request(for: .edit) == nil)
        #expect(empty.request(for: .pasteAfter) == nil)

        let pipe = Pipe()
        let encoder = try ProtocolWriter(output: pipe.fileHandleForWriting)
        for request in [select, paste, close, composer] {
            #expect(encoder.send(FrontendActionComposition.outbound(AgentChatView.Action.queue(request))) == .accepted)
        }
        // With nothing waiting, put back names only the removed message; it still needs that message.
        #expect(encoder.send(.agentQueueAction(.pasteAfter, origin: drawn.origin, row: nil, removed: drawn.removed.first?.identity)) == .accepted)
        guard case .rejected(.invalidPayload) = encoder.send(.agentQueueAction(.pasteAfter, origin: drawn.origin, row: row.identity, removed: nil)) else {
            Issue.record("A paste without a displayed removed message entered transport")
            return
        }
        #expect(encoder.waitForPendingWritesForTesting())
        try pipe.fileHandleForWriting.close()
        let raw = pipe.fileHandleForReading.readDataToEndOfFile()
        let record: [UInt8] = [0, 7, 114, 195, 169, 99, 111, 114, 100]
        let zeros = [UInt8](repeating: 0, count: 16)
        func expected(_ action: UInt8, pairs: [UInt8]) -> Data {
            Data([0, 0, 0, 48, 0x07, 0x76, action, 0x12, 0x34, 0x56, 0x78] + record + pairs)
        }
        let expectedActions = expected(0, pairs: [0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 3, 4, 5, 6, 7, 8] + zeros)
            + expected(3, pairs: [0, 0, 0, 0, 0, 0, 0, 32, 1, 2, 3, 4, 5, 6, 7, 8,
                                   0, 0, 0, 0, 0, 0, 0, 51, 8, 7, 6, 5, 4, 3, 2, 1])
            + expected(5, pairs: zeros + zeros) + expected(6, pairs: zeros + zeros)
            + expected(2, pairs: zeros + [0, 0, 0, 0, 0, 0, 0, 51, 8, 7, 6, 5, 4, 3, 2, 1])
        #expect(raw.prefix(expectedActions.count) == expectedActions)
        // Invalid payloads report a diagnostic frame, not a GUI action.
        try #require(raw.count > expectedActions.count)
        let diagnostic = raw.dropFirst(expectedActions.count)
        try #require(diagnostic.count > 5)
        let diagnosticLength = diagnostic.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        #expect(diagnosticLength == diagnostic.count - 4)
        #expect(diagnostic[diagnostic.startIndex + 4] == OP_LOG_MESSAGE)
    }

    /// The queue the dispatcher shows after the core commits one keyframe holding `commands`.
    private func committedQueue(_ commands: Data) throws -> Wire.AgentQueue? {
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: commands)
        return gui.agentQueueState.snapshot
    }

    private func visibleQueue(in packet: Data) throws -> Wire.AgentQueue {
        try #require(try committedQueue(packet))
    }

    private func framed(_ body: [UInt8]) -> Data {
        var result = Data([0xAE])
        result.append(contentsOf: withUnsafeBytes(of: UInt32(body.count).bigEndian, Array.init))
        result.append(contentsOf: body)
        return result
    }

    private func queueCommand(empty: Bool = false, rowRevision: UInt64 = 0x0102030405060708, removedPreview: [UInt8]? = nil) -> Data {
        var payload: [UInt8] = [1, 1, 0x12, 0x34, 0x56, 0x78]
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.bigEndian) { payload.append(contentsOf: $0) }
        }
        func string8(_ text: String) {
            append(UInt8(text.utf8.count))
            payload.append(contentsOf: text.utf8)
        }
        func string16(_ text: String) {
            append(UInt16(text.utf8.count))
            payload.append(contentsOf: text.utf8)
        }
        func row(id: UInt64, revision: UInt64, kind: UInt8, attachments: UInt16, preview: [UInt8]? = nil) {
            append(id)
            append(revision)
            append(kind)
            string8(String(id))
            let previewBytes = preview ?? Array("Preview \(id) 🧩".utf8)
            append(UInt16(previewBytes.count))
            payload.append(contentsOf: previewBytes)
            append(attachments)
            // more_lines, send_now, then the attachment labels.
            append(UInt16(kind == 1 ? 12 : 0))
            append(UInt8(kind == 1 ? 1 : 0))
            append(UInt8(attachments))
            for index in 0..<Int(attachments) { string16("file \(index).ex") }
        }
        string16("récord")
        string16("*minga-queue*")
        string16(empty ? "Queue" : "32 queued")
        string16(empty ? "" : "Removed, not sent.")
        append(UInt64(empty ? 0 : 32))
        if empty {
            payload += [1, 5]
            string8("q")
            string16("close")
            payload += [0, 0]
        } else {
            payload += [1, 3]
            string8("P")
            string16("before")
            payload.append(32)
            for id in 1...32 {
                row(id: UInt64(id), revision: rowRevision, kind: id == 32 ? 1 : 0, attachments: id == 32 ? 2 : 0)
            }
            payload.append(2)
            row(id: 51, revision: 0x0807060504030201, kind: 1, attachments: 0, preview: removedPreview)
            row(id: 52, revision: 7, kind: 0, attachments: 3)
        }
        string8("")
        string16(empty ? "Nothing queued." : "")
        string16(empty ? "Queued messages wait here." : "")
        payload += [0, empty ? 1 : 0]
        if empty {
            string8("queue_return_to_composer")
            string16("↩")
            string16("Back to the composer")
        }
        return framed(payload)
    }

    @Test("Unfocused queue collapses into a dashed outbox strip that expands on click, and focused queue shows inline hints and draft cards")
    func queueViewHeaderAndButtons() throws {
        let row1 = Wire.AgentQueue.Row(
            identity: .init(id: 1, revision: 1), kind: .followUp, label: "1",
            preview: "first line\n  indented", attachmentCount: 1,
            moreLines: 3, sendNow: true, attachments: ["retry-graph.png"]
        )
        let row2 = Wire.AgentQueue.Row(
            identity: .init(id: 2, revision: 1), kind: .followUp, label: "2",
            preview: "second queued draft", attachmentCount: 0,
            moreLines: 0, sendNow: true, attachments: []
        )
        let unfocused = Wire.AgentQueue(
            focused: false, origin: .init(workspaceID: 1, recordID: "c"),
            title: "Queued", summary: "2 queued", removedNote: "",
            selectedID: nil, hints: [], pending: [row1, row2], removed: [], empty: nil
        )
        var recorded: [AgentQueueRequest] = []
        let unfocusedView = AgentQueueView(queue: unfocused, maximumHeight: 260, sendAction: { recorded.append($0) })
            .environment(\.themeColors, PreviewFixtures.theme())
        let unfocusedTexts = try unfocusedView.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(!unfocusedTexts.contains("Queued"))
        #expect(unfocusedTexts.contains("+1 queued"))

        // Clicking the collapsed strip body / +N queued badge requests .select on the first item to expand.
        let expandButton = try unfocusedView.inspect().find(ViewType.Button.self) { btn in
            ((try? btn.accessibilityLabel().string()) ?? "").hasPrefix("Queued:")
        }
        try expandButton.tap()
        #expect(recorded == [unfocused.select(row1)])

        // Clicking the stepped peek edge underneath also requests .select on the first item.
        recorded.removeAll()
        let peekButton = try unfocusedView.inspect().find(ViewType.Button.self) { btn in
            (try? btn.accessibilityIdentifier()) == "queue.peek"
        }
        try peekButton.tap()
        #expect(recorded == [unfocused.select(row1)])

        // Unfocused queues with removed entries stay expanded rather than collapsing.
        let unfocusedWithRemoved = Wire.AgentQueue(
            focused: false, origin: .init(workspaceID: 1, recordID: "c"),
            title: "Queued", summary: "1 queued", removedNote: "Removed, not sent.",
            selectedID: nil, hints: [], pending: [row1], removed: [row2], empty: nil
        )
        let removedView = AgentQueueView(queue: unfocusedWithRemoved, maximumHeight: 260, sendAction: { _ in })
            .environment(\.themeColors, PreviewFixtures.theme())
        let removedTexts = try removedView.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(removedTexts.contains("Queued"))
        #expect(removedTexts.contains("Removed, not sent."))
        #expect(removedTexts.contains("second queued draft"))

        let sendNowBtn = try unfocusedView.inspect().find(ViewType.Button.self) { btn in
            (try? btn.accessibilityLabel().string()) == "Send now: interrupts the current turn and sends immediately"
        }
        let sendNowTexts = sendNowBtn.findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(sendNowTexts.contains("Send now"))

        for helpText in ["Edit in the composer", "Remove, not sent"] {
            let button = try unfocusedView.inspect().find(ViewType.Button.self) { btn in
                (try? btn.accessibilityLabel().string()) == helpText
            }
            let frame = try button.labelView().fixedFrame()
            #expect(frame.width == 24 && frame.height == 24)
        }

        let focused = Wire.AgentQueue(
            focused: true, origin: .init(workspaceID: 1, recordID: "c"),
            title: "Queued", summary: "2 queued", removedNote: "",
            selectedID: 1, hints: [.init(action: .close, key: "q", label: "close")],
            pending: [row1, row2], removed: [], empty: nil
        )
        let recorder = AnatomyPartRecorder()
        let host = NSHostingView(rootView: AgentQueueView(queue: focused, maximumHeight: 260, sendAction: { _ in })
            .environment(\.themeColors, PreviewFixtures.theme())
            .environment(\.anatomyPartRecorder, recorder))
        host.frame = CGRect(x: 0, y: 0, width: 420, height: 300)
        host.layoutSubtreeIfNeeded()
        #expect(recorder.frames.contains { $0.name == "queue.title" && $0.text == "Queued" })
        #expect(recorder.frames.contains { $0.name == "queue.summary" && $0.text == "2 queued" })
        #expect(recorder.frames.contains { $0.name == "queue.hintLabel" && $0.text == "close" })
        #expect(recorder.frames.contains { $0.name == "queue.hintKey" && $0.text == "q" })

        let focusedView = AgentQueueView(queue: focused, maximumHeight: 260, sendAction: { _ in })
            .environment(\.themeColors, PreviewFixtures.theme())
        let focusedTexts = try focusedView.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(focusedTexts.contains("+3 more lines"))
        #expect(focusedTexts.contains("retry-graph.png"))
        #expect(focusedTexts.contains("Send now"))
    }

    @Test("Empty focused queue renders a slim 1-line dashed capsule without Back to the composer, and collapsed previews strip inline backticks")
    func emptyCapsuleAndInlineBackticks() throws {
        let empty = Wire.AgentQueue(
            focused: true, origin: .init(workspaceID: 1, recordID: "c"),
            title: "Queued", summary: "0 queued", removedNote: "",
            selectedID: nil, hints: [.init(action: .close, key: "q", label: "close")],
            pending: [], removed: [],
            empty: Wire.EmptyList(glyph: "", title: "Nothing queued", why: "", selected: 0, actions: [])
        )
        let emptyView = AgentQueueView(queue: empty, maximumHeight: 260, sendAction: { _ in })
            .environment(\.themeColors, PreviewFixtures.theme())
        let emptyTexts = try emptyView.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(emptyTexts.contains("Nothing queued"))
        #expect(emptyTexts.contains("q"))
        #expect(emptyTexts.contains("close"))
        #expect(!emptyTexts.contains("Back to the composer"))

        let backtickRow = Wire.AgentQueue.Row(
            identity: .init(id: 9, revision: 1), kind: .followUp, label: "1",
            preview: "Check `AgentQueueView` and `tool_step.ex`", attachmentCount: 0,
            moreLines: 0, sendNow: true, attachments: []
        )
        let collapsed = Wire.AgentQueue(
            focused: false, origin: .init(workspaceID: 1, recordID: "c"),
            title: "Queued", summary: "1 queued", removedNote: "",
            selectedID: nil, hints: [], pending: [backtickRow], removed: [], empty: nil
        )
        let collapsedView = AgentQueueView(queue: collapsed, maximumHeight: 260, sendAction: { _ in })
            .environment(\.themeColors, PreviewFixtures.theme())
        let collapsedTexts = try collapsedView.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(collapsedTexts.contains("Check AgentQueueView and tool_step.ex"))
        #expect(collapsedTexts.contains("Send now"))
    }

    @Test("Recovered idle queue rows with sendNow enabled render Send and emit .sendNow with their exact revision")
    func idleRecoveredQueueControls() throws {
        let row = Wire.AgentQueue.Row(
            identity: .init(id: 42, revision: 7), kind: .followUp, label: "1",
            preview: "Recovered prompt after restart", attachmentCount: 1,
            moreLines: 0, sendNow: true, attachments: ["notes.md"]
        )
        let idle = Wire.AgentQueue(
            focused: true, origin: .init(workspaceID: 3, recordID: "reopened"),
            title: "Queued", summary: "1 queued", removedNote: "",
            selectedID: 42,
            hints: [
                .init(action: .sendNow, key: "s", label: "send"),
                .init(action: .remove, key: "dd", label: "remove"),
                .init(action: .close, key: "q", label: "close")
            ],
            pending: [row], removed: [], empty: nil
        )
        #expect(
            idle.request(for: .sendNow, row: row)
                == AgentQueueRequest(action: .sendNow, origin: idle.origin, row: row.identity)
        )
        let view = AgentQueueView(queue: idle, maximumHeight: 260, sendAction: { _ in })
            .environment(\.themeColors, PreviewFixtures.theme())
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(texts.contains("Recovered prompt after restart"))
        #expect(texts.contains("send"))
        #expect(texts.contains("Send now"))
    }
}
