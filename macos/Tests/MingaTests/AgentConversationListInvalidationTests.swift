import AppKit
import MingaCore
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing

@MainActor
private final class EvaluationCounter {
    var count = 0
}

/// Reports each processed composer caret change so the test knows SwiftUI has
/// run the update transaction for that composer frame.
@MainActor
private struct ComposerCaretObservationProbe: View {
    let state: AgentChatState
    let changed: AsyncStream<UInt16>.Continuation

    var body: some View {
        Color.clear.onChange(of: state.promptCursorCol) { _, column in
            changed.yield(column)
        }
    }
}

/// Reports each processed transcript replacement.
@MainActor
private struct TranscriptObservationProbe: View {
    let state: AgentChatState
    let changed: AsyncStream<Int>.Continuation

    var body: some View {
        Color.clear.onChange(of: state.messages.count) { _, count in
            changed.yield(count)
        }
    }
}

@Suite("Agent conversation list invalidation")
struct AgentConversationListInvalidationTests {
    @Test("Composer updates do not re-evaluate the conversation list", arguments: [0, 100, 10_000])
    @MainActor func composerUpdatesSkipConversationList(messageCount: Int) async throws {
        let state = AgentChatState(visible: true, model: "test-model")
        state.seed(messages: (0..<messageCount).map { .assistant(id: $0, text: "Reply \($0)") })
        let counter = EvaluationCounter()
        let caretValues = AsyncStream.makeStream(of: UInt16.self, bufferingPolicy: .bufferingNewest(64))
        var carets = caretValues.stream.makeAsyncIterator()
        defer { caretValues.continuation.finish() }
        let transcriptValues = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(8))
        var transcripts = transcriptValues.stream.makeAsyncIterator()
        defer { transcriptValues.continuation.finish() }

        let root = AgentChatView(state: state, isInsertMode: true, sendAction: { _ in })
            .environment(\.themeColors, ThemeColors())
            .environment(\.agentConversationListEvaluationProbe, AgentConversationListEvaluationProbe { counter.count += 1 })
            .background(ComposerCaretObservationProbe(state: state, changed: caretValues.continuation))
            .background(TranscriptObservationProbe(state: state, changed: transcriptValues.continuation))
        let hostingView = NSHostingView(rootView: AnyView(root))
        hostingView.frame = CGRect(origin: .zero, size: CGSize(width: 760, height: 600))
        let window = NSWindow(contentRect: hostingView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hostingView
        defer {
            window.orderOut(nil)
            window.contentView = nil
            hostingView.rootView = AnyView(EmptyView())
        }
        hostingView.layoutSubtreeIfNeeded()
        try #require(counter.count > 0, "The conversation list must render before composer updates")
        let baseline = counter.count

        let completion = Wire.PromptCompletion(
            type: 1, selected: 0, anchorLine: 0, anchorCol: 0,
            candidates: [.init(name: "/help", detail: "Show help", id: "help"), .init(name: "/model", detail: "Pick a model", id: "model")]
        )
        // Cross each presentation transition once: type, move the caret without editing, grow a line, open completion, then close it.
        let frames: [(prompt: String, col: UInt16, rows: UInt8, completing: Bool)] = [
            ("abc", 3, 1, false), ("abc", 2, 1, false), ("abc\nx", 1, 2, false),
            ("abc\n/he", 3, 2, true), ("abc\n/help", 5, 2, false),
        ]
        for frame in frames {
            state.update(
                visible: true, status: .idle, model: "test-model", thinkingLevel: "medium",
                prompt: frame.prompt, promptLineCount: frame.rows,
                promptCursorLine: UInt16(frame.rows - 1), promptCursorCol: frame.col, promptMode: .insert,
                promptVisibleRows: frame.rows, promptCompletion: frame.completing ? completion : nil
            )
            let observed = await carets.next()
            try #require(observed == frame.col, "SwiftUI must process the caret update for \(frame.prompt)")
            hostingView.layoutSubtreeIfNeeded()
        }
        #expect(counter.count == baseline, "Composer frames re-evaluated the conversation list \(counter.count - baseline) times")

        // Control: a transcript change re-evaluates the list through the same probe.
        state.seed(messages: [.assistant(id: messageCount, text: "A new reply")])
        let replaced = await transcripts.next()
        try #require(replaced == 1)
        hostingView.layoutSubtreeIfNeeded()
        #expect(counter.count > baseline)
    }
}

@Suite("Agent transcript file change with a 2,000-message history")
struct AgentTranscriptFileChangeTests {
    @Test("a file-change frame keeps the draft while SwiftUI processes it at default and narrow width")
    @MainActor func fileChangeKeepsDraft() async throws {
        // The transcript reaches the chat from the shared Rust core's committed conversation, as in the app.
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        let state = gui.agentChatState
        var history: [ChatMessageEntry] = []
        history.reserveCapacity(2_000)
        for id in 1...2_000 {
            history.append(id.isMultiple(of: 2) ? .assistant(id: id, text: "Reply \(id)") : .user(id: id, text: "Question \(id)"))
        }
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(
            status: .executingTool, model: "test-model", thinkingLevel: "medium",
            prompt: "unfinished draft", promptCursorCol: 16, promptMode: .insert
        ) + TranscriptWire.agentTranscript(.fullReplace, epoch: 1, history))
        try #require(state.messages.count == 2_000 && state.prompt == "unfinished draft")
        let transcriptValues = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(8))
        var transcripts = transcriptValues.stream.makeAsyncIterator()
        defer { transcriptValues.continuation.finish() }

        let root = AgentChatView(state: state, isInsertMode: true, sendAction: { _ in })
            .environment(\.themeColors, ThemeColors())
            .background(TranscriptObservationProbe(state: state, changed: transcriptValues.continuation))
        let hostingView = NSHostingView(rootView: AnyView(root))
        hostingView.frame = CGRect(origin: .zero, size: CGSize(width: 900, height: 820))
        let window = NSWindow(contentRect: hostingView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hostingView
        defer {
            window.orderOut(nil)
            window.contentView = nil
            hostingView.rootView = AnyView(EmptyView())
        }
        hostingView.layoutSubtreeIfNeeded()

        let fileChange = ChatMessageEntry.toolCall(
            id: 2_001, name: "edit_file", summary: "lib/minga/changed.ex", status: 1, isError: false, collapsed: true,
            autoApprovedScope: 0, durationMs: 12, result: "Updated lib/minga/changed.ex", previewKind: 0, previewLines: []
        )
        let built = dispatcher.mainTranscript.entriesBuilt
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .append(trimFront: 0, baseCount: 2_000), epoch: 1, [fileChange]
        ))
        #expect(dispatcher.mainTranscript.entriesBuilt == built + 1, "only the added message is built")
        let count = await transcripts.next()
        try #require(count == 2_001, "SwiftUI must process the file-change frame")
        hostingView.layoutSubtreeIfNeeded()

        #expect(state.prompt == "unfinished draft")
        #expect(state.promptCursorCol == 16)
        #expect(state.promptMode == .insert)
        let rows = AgentTranscriptRows(state.messages)
        #expect(rows.count == 2_001)
        #expect(rows[2_000] == AgentTranscriptRow(id: 2_001, offset: 2_000))
        #expect(rows[1_999] == AgentTranscriptRow(id: 2_000, offset: 1_999))

        // Resize the mounted window to narrow width and verify a second append keeps the draft and incremental build count.
        let narrowSize = CGSize(width: 420, height: 820)
        window.setContentSize(narrowSize)
        hostingView.frame = CGRect(origin: .zero, size: narrowSize)
        hostingView.layoutSubtreeIfNeeded()

        let narrowFileChange = ChatMessageEntry.toolCall(
            id: 2_002, name: "edit_file", summary: "lib/minga/narrow.ex", status: 1, isError: false, collapsed: true,
            autoApprovedScope: 0, durationMs: 8, result: "Updated lib/minga/narrow.ex", previewKind: 0, previewLines: []
        )
        let builtAfterFirst = dispatcher.mainTranscript.entriesBuilt
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .append(trimFront: 0, baseCount: 2_001), epoch: 1, [narrowFileChange]
        ))
        #expect(dispatcher.mainTranscript.entriesBuilt == builtAfterFirst + 1, "only the narrow-width message is built")
        let narrowCount = await transcripts.next()
        try #require(narrowCount == 2_002, "SwiftUI must process the narrow-width file-change frame")
        hostingView.layoutSubtreeIfNeeded()

        #expect(state.prompt == "unfinished draft")
        #expect(state.promptCursorCol == 16)
        #expect(state.promptMode == .insert)
        let narrowRows = AgentTranscriptRows(state.messages)
        #expect(narrowRows.count == 2_002)
        #expect(narrowRows[2_001] == AgentTranscriptRow(id: 2_002, offset: 2_001))
    }
}

@Suite("Agent transcript revision")
struct AgentTranscriptRevisionTests {
    @Test("The revision advances only when the stored transcript is replaced")
    @MainActor func revisionTracksTranscriptReplacement() {
        let state = AgentChatState()
        let initial = state.transcriptRevision

        state.update(
            visible: true, status: .thinking, model: "test-model", thinkingLevel: "high",
            prompt: "draft", promptLineCount: 2, promptCursorLine: 1, promptCursorCol: 3,
            promptMode: .insert, promptVisibleRows: 2, promptCompletion: nil
        )
        #expect(state.transcriptRevision == initial, "Chrome and composer updates must not advance the revision")

        state.publishTranscript(AgentTranscriptMessages(entries: [.user(id: 1, text: "hi")]), epoch: 1, truncated: false)
        #expect(state.transcriptRevision == initial &+ 1)

        // Streaming growth keeps the count and still advances the revision.
        state.publishTranscript(AgentTranscriptMessages(entries: [.user(id: 1, text: "hi there")]), epoch: 1, truncated: false)
        #expect(state.messages.count == 1)
        #expect(state.transcriptRevision == initial &+ 2)

        state.hide()
        #expect(state.transcriptRevision == initial &+ 3)
        #expect(state.messages.isEmpty)

        state.seed(messages: [.user(id: 2, text: "seeded")])
        #expect(state.transcriptRevision == initial &+ 4)
    }
}
