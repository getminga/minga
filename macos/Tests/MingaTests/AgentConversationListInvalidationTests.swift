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

/// Reports each processed transcript revision, including in-place streaming updates.
@MainActor
private struct TranscriptRevisionObservationProbe: View {
    let state: AgentChatState
    let changed: AsyncStream<UInt64>.Continuation

    var body: some View {
        Color.clear.onChange(of: state.transcriptRevision) { _, revision in
            changed.yield(revision)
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

    @Test("Sticky prompt bar clears once a newly added active prompt is measured on screen")
    @MainActor func stickyPromptBarClearsWhenNewActivePromptIsVisible() async throws {
        let state = AgentChatState(visible: true, model: "test-model")
        var initial: [ChatMessageEntry] = [.user(id: 1, text: "Earlier prompt")]
        for id in 2...40 {
            initial.append(.assistant(id: id, text: "Long reply paragraph \(id) filling the transcript viewport."))
        }
        state.seed(messages: initial)

        let transcriptValues = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(8))
        var transcripts = transcriptValues.stream.makeAsyncIterator()
        defer { transcriptValues.continuation.finish() }

        let root = AgentChatView(state: state, isInsertMode: true, sendAction: { _ in })
            .environment(\.themeColors, ThemeColors())
            .environment(\.motionPaused, true)
            .background(TranscriptObservationProbe(state: state, changed: transcriptValues.continuation))
        let hostingView = NSHostingView(rootView: AnyView(root))
        hostingView.frame = CGRect(origin: .zero, size: CGSize(width: 760, height: 420))
        let window = NSWindow(contentRect: hostingView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hostingView
        defer {
            window.orderOut(nil)
            window.contentView = nil
            hostingView.rootView = AnyView(EmptyView())
        }
        hostingView.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        hostingView.layoutSubtreeIfNeeded()

        // Append a new follow-up user prompt at the bottom of the overflowing transcript.
        var updated = initial
        updated.append(.user(id: 41, text: "Brand new follow up"))
        state.seed(messages: updated)
        _ = await transcripts.next()
        hostingView.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        hostingView.layoutSubtreeIfNeeded()

        func collectLabels(_ element: AnyObject, into out: inout [String]) {
            if let label = (element as? NSAccessibilityProtocol)?.accessibilityLabel(), !label.isEmpty {
                out.append(label)
            }
            if let children = (element as? NSAccessibilityProtocol)?.accessibilityChildren() as? [AnyObject] {
                for child in children { collectLabels(child, into: &out) }
            }
        }
        var labels: [String] = []
        collectLabels(hostingView, into: &labels)
        #expect(!labels.contains("Jump to prompt: Brand new follow up"), "Sticky prompt bar must not stay stuck when the new prompt is visible on screen")
    }

    @Test("Streaming revisions and live rail collapse keep auto-follow active without showing Follow output")
    @MainActor func streamingAndRailCollapseStaysAnchored() async throws {
        let state = AgentChatState(visible: true, model: "test-model")
        var seedEntries: [ChatMessageEntry] = [.user(id: 1, text: "Inspect the parser and fix the bug")]
        for id in 2...20 {
            seedEntries.append(.assistant(id: id, text: "Previous turn context line \(id) that fills the scroll viewport."))
        }
        seedEntries.append(.thinking(id: 21, text: "Line 1\nLine 2\nLine 3", collapsed: false, durationMs: 0))
        seedEntries.append(.toolCall(
            id: 22, name: "read_file", summary: "lib/parser.ex", status: 0, isError: false,
            collapsed: true, autoApprovedScope: 1, durationMs: 0, result: "", previewKind: 0, previewLines: [],
            step: .init(text: "Reading lib/parser.ex", state: 1)
        ))
        state.update(
            visible: true, status: .executingTool, model: "test-model", thinkingLevel: "medium",
            prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
            promptMode: .normal, promptVisibleRows: 1, promptCompletion: nil
        )
        state.publishTranscript(AgentTranscriptMessages(entries: seedEntries), epoch: 1, truncated: false)

        let revisionValues = AsyncStream.makeStream(of: UInt64.self, bufferingPolicy: .bufferingNewest(16))
        var revisions = revisionValues.stream.makeAsyncIterator()
        defer { revisionValues.continuation.finish() }

        let root = AgentChatView(state: state, isInsertMode: false, sendAction: { _ in })
            .environment(\.themeColors, ThemeColors())
            .environment(\.motionPaused, true)
            .background(TranscriptRevisionObservationProbe(state: state, changed: revisionValues.continuation))
        let hostingView = NSHostingView(rootView: AnyView(root))
        hostingView.frame = CGRect(origin: .zero, size: CGSize(width: 760, height: 420))
        let window = NSWindow(contentRect: hostingView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hostingView
        defer {
            window.orderOut(nil)
            window.contentView = nil
            hostingView.rootView = AnyView(EmptyView())
        }
        hostingView.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        hostingView.layoutSubtreeIfNeeded()

        // Finish the tool rail and stream prose chunks, collapsing the live rail height while growing the reply.
        seedEntries[seedEntries.count - 2] = .thinking(id: 21, text: "Line 1\nLine 2\nLine 3", collapsed: true, durationMs: 420)
        seedEntries[seedEntries.count - 1] = .toolCall(
            id: 22, name: "read_file", summary: "lib/parser.ex", status: 1, isError: false,
            collapsed: true, autoApprovedScope: 1, durationMs: 120, result: "ok", previewKind: 0, previewLines: [],
            step: .init(text: "Read lib/parser.ex", state: 6)
        )
        state.update(
            visible: true, status: .thinking, model: "test-model", thinkingLevel: "medium",
            prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
            promptMode: .normal, promptVisibleRows: 1, promptCompletion: nil
        )
        var streamed = seedEntries
        streamed.append(.assistant(id: 23, text: "First streamed chunk."))
        state.publishTranscript(AgentTranscriptMessages(entries: streamed), epoch: 1, truncated: false)
        _ = await revisions.next()
        hostingView.layoutSubtreeIfNeeded()

        streamed[streamed.count - 1] = .assistant(id: 23, text: "First streamed chunk.\n\nSecond paragraph with final conclusion.")
        state.update(
            visible: true, status: .idle, model: "test-model", thinkingLevel: "medium",
            prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
            promptMode: .normal, promptVisibleRows: 1, promptCompletion: nil
        )
        state.publishTranscript(AgentTranscriptMessages(entries: streamed), epoch: 1, truncated: false)
        _ = await revisions.next()
        try await Task.sleep(for: .milliseconds(100))
        hostingView.layoutSubtreeIfNeeded()

        func collectLabels(_ element: AnyObject, into out: inout [String]) {
            if let label = (element as? NSAccessibilityProtocol)?.accessibilityLabel(), !label.isEmpty {
                out.append(label)
            }
            if let children = (element as? NSAccessibilityProtocol)?.accessibilityChildren() as? [AnyObject] {
                for child in children { collectLabels(child, into: &out) }
            }
        }
        var labels: [String] = []
        collectLabels(hostingView, into: &labels)
        #expect(!labels.contains("Follow output"), "Streaming and rail collapse must stay anchored without falsely showing Follow output")
    }
}

@Suite("Agent transcript file change with a 2,000-message history")
struct AgentTranscriptFileChangeTests {
    @Test("consecutive file-change frames keep the existing draft")
    @MainActor func fileChangeKeepsDraft() throws {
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

        for (index, path) in ["lib/minga/changed.ex", "lib/minga/next.ex"].enumerated() {
            let priorCount = 2_000 + index
            let base = UInt32(index + 1)
            let fileChange = ChatMessageEntry.toolCall(
                id: priorCount + 1, name: "edit_file", summary: path, status: 1, isError: false, collapsed: true,
                autoApprovedScope: 0, durationMs: 12, result: "Updated \(path)", previewKind: 0, previewLines: []
            )
            let built = dispatcher.mainTranscript.entriesBuilt
            harness.send(CoreFrameHarness.delta(frameSeq: base + 1, base: base), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
                .append(trimFront: 0, baseCount: UInt32(priorCount)), epoch: 1, [fileChange]
            ))

            #expect(dispatcher.mainTranscript.entriesBuilt == built + 1, "only the added message is built")
            #expect(state.prompt == "unfinished draft")
            #expect(state.promptCursorCol == 16)
            #expect(state.promptMode == .insert)
            let rows = AgentTranscriptRows(state.messages)
            try #require(rows.count == priorCount + 1)
            #expect(rows[priorCount] == AgentTranscriptRow(id: priorCount + 1, offset: priorCount))
            #expect(rows[priorCount - 1] == AgentTranscriptRow(id: priorCount, offset: priorCount - 1))
        }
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
