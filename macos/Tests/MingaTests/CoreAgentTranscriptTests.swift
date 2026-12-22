import Foundation
import MingaCore
import MingaProtocol
@testable import MingaUI
import Testing

/// The agent transcript and the subagent peek as the shell presents them from the shared Rust core's committed conversation (`CoreTranscriptPublisher`, `CoreAgentTranscript`).
@Suite("Agent transcript from the core")
@MainActor
struct CoreAgentTranscriptTests {
    private func user(_ id: Int, _ text: String) -> ChatMessageEntry { .user(id: id, text: text) }
    private func assistant(_ id: Int, _ text: String) -> ChatMessageEntry { .assistant(id: id, text: text) }

    private func text(_ entry: ChatMessageEntry) -> String {
        switch entry {
        case .user(_, let text), .assistant(_, let text), .system(_, let text, _): text
        default: ""
        }
    }

    private func makeFeed() -> (CoreFrameHarness, CommandDispatcher, GUIState) {
        let gui = GUIState()
        let harness = CoreFrameHarness()
        return (harness, harness.makeDispatcher(guiState: gui), gui)
    }

    @Test("rows expose each message identity and offset by index and by iteration", arguments: [0, 1, 100, 10_000])
    func rowsMatchTranscript(messageCount: Int) {
        let (harness, dispatcher, gui) = makeFeed()
        let entries = (0..<messageCount).map { assistant($0 * 3 + 7, "m\($0)") }
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(.fullReplace, epoch: 1, entries))
        let rows = AgentTranscriptRows(gui.agentChatState.messages)

        #expect(rows.count == messageCount)
        #expect(rows.isEmpty == (messageCount == 0))
        var iterated: [AgentTranscriptRow] = []
        for row in rows { iterated.append(row) }
        var indexed: [AgentTranscriptRow] = []
        for index in rows.indices { indexed.append(rows[index]) }
        #expect(iterated == indexed)
        #expect(indexed.map(\.offset) == Array(0..<messageCount))
        #expect(indexed.map(\.id) == entries.map(\.id))
        for row in [indexed.first, indexed.last].compactMap({ $0 }) {
            #expect(rows.message(at: row).id == row.id)
        }
    }

    @Test("each message is its own box, a reply is one box, and exchanges are set further apart than a reply from its message")
    func turnBoxes() {
        let state = AgentChatState()
        state.seed(messages: [
            user(1, "a"), user(2, "b"), assistant(3, "c"), .system(id: 4, text: "s", isError: false),
            user(5, "d"), assistant(6, "e"), user(7, "f"),
        ])
        let rows = AgentTranscriptRows(state.messages)
        let placements = rows.map { rows.turnPlacement(of: $0) }
        #expect(placements.map(\.speaker) == [.you, .you, .minga, .minga, .you, .minga, .you])
        #expect(placements.map(\.opens) == [true, true, true, false, true, true, true])
        #expect(placements.map(\.closes) == [true, true, false, true, true, true, true])
        #expect(placements.map(\.gap) == [.none, .withinExchange, .withinExchange, .none, .betweenExchanges, .withinExchange, .betweenExchanges])
        #expect(AgentTurnPlacement.Gap.betweenExchanges.height > AgentTurnPlacement.Gap.withinExchange.height)
    }

    @Test("rows captured from an older transcript keep their entries and dividers after newer frames, a reconnection and a hidden chat")
    func deferredRowsStayOnTheirTranscript() {
        let (harness, dispatcher, gui) = makeFeed()
        let state = gui.agentChatState
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(model: "m")
            + TranscriptWire.agentTranscript(.fullReplace, epoch: 1, [
                assistant(1, "intro"), user(2, "first"), assistant(3, "streaming"), user(4, "second"),
            ]))
        let captured = AgentTranscriptRows(state.messages)
        let capturedRows = Array(captured)
        let expectedText = capturedRows.map { text(captured.message(at: $0)) }
        let expectedPlacements = capturedRows.map { captured.turnPlacement(of: $0) }
        #expect(expectedText == ["intro", "first", "streaming", "second"])
        #expect(expectedPlacements.map(\.gap) == [.none, .betweenExchanges, .withinExchange, .betweenExchanges])

        // Streaming tail replacement, front trim, a session replacement, and a hidden chat.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .append(trimFront: 0, baseCount: 2), epoch: 1, [assistant(3, "streaming done"), user(4, "second")]
        ))
        #expect(text(AgentTranscriptRows(state.messages).message(at: AgentTranscriptRow(id: 3, offset: 2))) == "streaming done")
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .append(trimFront: 2, baseCount: 2), epoch: 1, []
        ))
        let trimmedRows = AgentTranscriptRows(state.messages)
        #expect(Array(trimmedRows).map(\.id) == [3, 4])
        #expect(text(trimmedRows.message(at: trimmedRows[0])) == "streaming done")
        #expect(trimmedRows.turnPlacement(of: trimmedRows[1]).gap == .betweenExchanges)
        #expect(trimmedRows.turnPlacement(of: trimmedRows[0]).gap == .none, "the first row after a trim has no predecessor")
        harness.send(CoreFrameHarness.delta(frameSeq: 4, base: 3), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .fullReplace, epoch: 2, [user(9, "fresh")]
        ))
        #expect(Array(AgentTranscriptRows(state.messages)).map(\.id) == [9])
        harness.send(CoreFrameHarness.delta(frameSeq: 5, base: 4), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(visible: false))
        #expect(AgentTranscriptRows(state.messages).isEmpty)
        dispatcher.replaceConnection(with: 2)
        #expect(AgentTranscriptRows(state.messages).isEmpty)

        #expect(Array(captured) == capturedRows)
        #expect(capturedRows.map { text(captured.message(at: $0)) } == expectedText)
        #expect(capturedRows.map { captured.turnPlacement(of: $0) } == expectedPlacements)
    }

    @Test("a frame that leaves the transcript alone publishes nothing and builds nothing, for short and long histories", arguments: [100, 10_000])
    func unrelatedFramesBuildNoEntries(messageCount: Int) {
        let (harness, dispatcher, gui) = makeFeed()
        let entries = (0..<messageCount).map { user($0 + 1, "resident \($0)") }
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(model: "m")
            + TranscriptWire.agentTranscript(.fullReplace, epoch: 1, entries))
        let built = dispatcher.mainTranscript.entriesBuilt
        let revision = gui.agentChatState.transcriptRevision
        #expect(built == messageCount)

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1, [.setCursorShape(.beam)]), to: dispatcher)
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(model: "other"))
        harness.send(CoreFrameHarness.keyframe(frameSeq: 4), to: dispatcher)

        #expect(gui.agentChatState.model == "other")
        #expect(dispatcher.mainTranscript.entriesBuilt == built)
        #expect(gui.agentChatState.transcriptRevision == revision)
        #expect(gui.agentChatState.messages.count == messageCount)
    }

    @Test("a streaming patch rebuilds only the message whose identity changed, and every kept entry is the one built before")
    func streamingPatchRebuildsOnlyChangedMessages() {
        let (harness, dispatcher, gui) = makeFeed()
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .fullReplace, epoch: 1, [user(1, "a"), assistant(2, "b"), assistant(3, "c")]
        ))
        #expect(dispatcher.mainTranscript.entriesBuilt == 3)
        var frame: UInt32 = 1
        for chunk in ["c1", "c12", "c123"] {
            frame += 1
            harness.send(CoreFrameHarness.delta(frameSeq: frame, base: frame - 1), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
                .append(trimFront: 0, baseCount: 2), epoch: 1, [assistant(3, chunk)]
            ))
            #expect(text(gui.agentChatState.messages[2]) == chunk)
        }
        #expect(dispatcher.mainTranscript.entriesBuilt == 6)

        // A trimmed front and a new message: only the new one is built.
        harness.send(CoreFrameHarness.delta(frameSeq: frame + 1, base: frame), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .append(trimFront: 1, baseCount: 2), epoch: 1, [user(4, "d")]
        ))
        #expect(gui.agentChatState.messages.map(\.id) == [2, 3, 4])
        #expect(dispatcher.mainTranscript.entriesBuilt == 7)

        // Reading every entry builds nothing more.
        let all = gui.agentChatState.messages.map(text)
        #expect(all == ["b", "c123", "d"])
        #expect(dispatcher.mainTranscript.entriesBuilt == 7)
    }

    @Test("the subagent peek and its child transcript publish together, a new child starts empty, and a keyframe without the peek closes it")
    func peekMetadataAndTranscriptMoveTogether() {
        func peek(_ token: String) -> Wire.SubagentPeek {
            let rect = Wire.SubagentPeek.Rect(row: 1, col: 2, width: 40, height: 20)
            let pane = Wire.SubagentPeek.Pane(
                windowID: 8, parentRect: rect, peekRect: rect, token: token, parent: "Parent", title: "Child \(token)",
                state: 1, elapsed: "2s", index: 1, siblings: [.init(token: token, title: "Child", state: 1)],
                brief: "Brief", result: "", prompt: "", cursorRow: 0, cursorColumn: 0, flags: 1, notice: ""
            )
            return .init(parentWindowID: 7, steps: [.init(entryID: 1, token: token, label: "Started", report: "r")], pane: pane)
        }
        let (harness, dispatcher, gui) = makeFeed()
        let peekState = gui.subagentPeekState
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: TranscriptWire.subagentPeek(peek("one"))
            + TranscriptWire.peekTranscript(.fullReplace, epoch: 3, [assistant(1, "child says")]))
        #expect(peekState.metadata == peek("one"))
        #expect(peekState.transcript.messages.map(\.id) == [1])
        #expect(peekState.transcript.transcriptEpoch == 3)
        #expect(gui.agentChatState.messages.isEmpty, "the child's transcript is not the main one")

        // The same child streams; its metadata is unchanged.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: TranscriptWire.peekTranscript(
            .append(trimFront: 0, baseCount: 1), epoch: 3, [assistant(2, "more")]
        ))
        #expect(peekState.transcript.messages.map(\.id) == [1, 2])
        #expect(dispatcher.peekTranscript.entriesBuilt == 2)

        // Another child drops the previous child's transcript in the same frame its metadata arrives.
        harness.send(CoreFrameHarness.delta(frameSeq: 3, base: 2), to: dispatcher, coreOnly: TranscriptWire.subagentPeek(peek("two")))
        #expect(peekState.metadata.pane?.token == "two")
        #expect(peekState.transcript.messages.isEmpty)

        harness.send(CoreFrameHarness.delta(frameSeq: 4, base: 3), to: dispatcher, coreOnly: TranscriptWire.peekTranscript(
            .fullReplace, epoch: 1, [user(5, "second child")]
        ))
        #expect(peekState.transcript.messages.map(\.id) == [5])

        // A keyframe that does not carry the peek closes it, and its transcript with it.
        harness.send(CoreFrameHarness.keyframe(frameSeq: 5), to: dispatcher)
        #expect(peekState.metadata == .empty)
        #expect(peekState.transcript.messages.isEmpty)
    }

    @Test("tool calls and approvals carry the line counts, start time, Stop key and filename their update's details companion gave them")
    func detailsReachTheirEntries() throws {
        let (harness, dispatcher, gui) = makeFeed()
        let step = Wire.ToolStep(text: "Editing", state: 1, diffCounts: .init(added: 3, removed: 0), startedAtUnixMs: 1_800_000_000_000, stopKey: "\u{2318}.")
        let approval = Wire.ApprovalOffer(
            accessLines: [], ruleText: "", actions: [Wire.ApprovalAction(key: "y", decision: .approve, label: "Allow once")],
            filename: "lib/\u{3bb}.ex", diffCounts: .init(added: 0, removed: 2)
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(model: "m")
            + TranscriptWire.agentTranscript(.fullReplace, epoch: 4, [
                user(1, "edit it"),
                .toolCall(id: 2, name: "edit_file", summary: "lib/a.ex", status: 0, isError: false, collapsed: false,
                          autoApprovedScope: 0, durationMs: 0, result: "", previewKind: 0, previewLines: [], step: step),
                .approvalToolCall(id: 3, name: "edit_file", summary: "lib/b.ex", toolCallId: "t", sessionId: "s", requestId: "r",
                                  previewKind: 0, previewLines: [], offer: approval),
                .toolCall(id: 4, name: "read_file", summary: "lib/c.ex", status: 1, isError: false, collapsed: false,
                          autoApprovedScope: 0, durationMs: 9, result: "ok", previewKind: 0, previewLines: []),
            ]))
        let messages = gui.agentChatState.messages
        #expect(messages.count == 4)
        guard case .toolCall(_, _, _, _, _, _, _, _, _, _, _, _, _, let held) = messages[1] else { Issue.record("a tool call"); return }
        #expect(held == step)
        guard case .approvalToolCall(_, _, _, _, _, _, _, _, let offer) = messages[2] else { Issue.record("an approval"); return }
        #expect(offer == approval)
        guard case .toolCall(_, _, _, _, _, _, _, _, _, _, _, _, _, let plain) = messages[3] else { Issue.record("a tool call"); return }
        #expect(plain == Wire.ToolStep(), "a message no detail names has none")

        // A streaming patch resends the running tool without details; the approval it keeps keeps its own.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .append(trimFront: 0, baseCount: 1), epoch: 4, [
                .toolCall(id: 2, name: "edit_file", summary: "lib/a.ex", status: 1, isError: false, collapsed: false,
                          autoApprovedScope: 0, durationMs: 12, result: "done", previewKind: 0, previewLines: []),
                .approvalToolCall(id: 3, name: "edit_file", summary: "lib/b.ex", toolCallId: "t", sessionId: "s", requestId: "r",
                                  previewKind: 0, previewLines: [], offer: approval),
            ]))
        let patched = gui.agentChatState.messages
        guard case .toolCall(_, _, _, _, _, _, _, _, _, _, _, _, _, let finished) = patched[1] else { Issue.record("a tool call"); return }
        #expect(finished == Wire.ToolStep())
        guard case .approvalToolCall(_, _, _, _, _, _, _, _, let resent) = patched[2] else { Issue.record("an approval"); return }
        #expect(resent == approval)
    }

    @Test("each message's local time and reply footer come from its update's details companion, held as sent")
    func presentationsReachTheirEntries() throws {
        let (harness, dispatcher, gui) = makeFeed()
        let approval = Wire.ApprovalOffer(
            accessLines: [], ruleText: "", actions: [Wire.ApprovalAction(key: "y", decision: .approve, label: "Allow once")]
        )
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: CoreFrameHarness.agentChat(model: "m")
            + TranscriptWire.agentTranscript(.fullReplace, epoch: 4, [
                user(1, "edit it"),
                .approvalToolCall(id: 2, name: "edit_file", summary: "lib/b.ex", toolCallId: "t", sessionId: "s", requestId: "r",
                                  previewKind: 0, previewLines: [], offer: approval),
                .assistant(id: 3, text: "done"),
                .assistant(id: 4, text: "odd"),
                .assistant(id: 5, text: "plain"),
            ], presentations: [
                1: .init(timestamp: "8:55 PM", occurredAtUnixMs: 1_800_000_000_000),
                2: .init(footerKind: 1, footerLabel: "Waiting for you"),
                3: .init(timestamp: "8:56 PM", footerKind: 2, footerLabel: "1 file changed", footerDuration: "12 s", occurredAtUnixMs: 1_800_000_060_000),
                // A footer kind the protocol does not name draws none, and text that is not UTF-8 shows U+FFFD; neither refuses the frame.
                4: .init(raw: [0x38, 0xFF], footerKind: 7, footerLabel: Array("ignored".utf8), footerDuration: []),
            ]))
        let messages = gui.agentChatState.messages
        #expect(messages.map(\.id) == [1, 2, 3, 4, 5])
        #expect(messages.presentation(at: 0) == .init(timestamp: "8:55 PM", footer: nil, occurredAtUnixMs: 1_800_000_000_000))
        #expect(messages.presentation(at: 1) == .init(timestamp: nil, footer: .waiting(label: "Waiting for you")))
        #expect(messages.presentation(at: 2) == .init(timestamp: "8:56 PM", footer: .changed(label: "1 file changed", duration: "12 s"), occurredAtUnixMs: 1_800_000_060_000))
        #expect(messages.presentation(at: 3) == .init(timestamp: "8\u{FFFD}", footer: nil))
        #expect(messages.presentation(at: 4) == nil, "a message no detail names has no presentation")

        // A resent row with no detail has none; the kept prefix keeps its own.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: TranscriptWire.agentTranscript(
            .append(trimFront: 0, baseCount: 2), epoch: 4, [.assistant(id: 3, text: "done!")]))
        let patched = gui.agentChatState.messages
        #expect(patched.presentation(at: 0) == .init(timestamp: "8:55 PM", footer: nil, occurredAtUnixMs: 1_800_000_000_000))
        #expect(patched.presentation(at: 1) == .init(timestamp: nil, footer: .waiting(label: "Waiting for you")))
        #expect(patched.presentation(at: 2) == nil)
    }

    @Test("a subagent draft that is not UTF-8 shows U+FFFD and is marked lossy, so a click on it keeps the BEAM's cursor")
    func peekDraftThatIsNotUTF8IsLossy() throws {
        let rect = Wire.SubagentPeek.Rect(row: 1, col: 2, width: 40, height: 20)
        let pane = Wire.SubagentPeek.Pane(
            windowID: 8, parentRect: rect, peekRect: rect, token: "one", parent: "Parent", title: "Child",
            state: 1, elapsed: "2s", index: 1, siblings: [.init(token: "one", title: "Child", state: 1)],
            brief: "", result: "", prompt: "PROMPTX", cursorRow: 0, cursorColumn: 2, flags: 3, notice: ""
        )
        var command = TranscriptWire.subagentPeek(.init(parentWindowID: 7, steps: [], pane: pane))
        // Swap the draft for bytes that are not UTF-8 and fix the command's length.
        let placeholder = Data([0, 0, 0, 7]) + Data("PROMPTX".utf8)
        let range = try #require(command.range(of: placeholder))
        command.replaceSubrange(range, with: Data([0, 0, 0, 3, 0x61, 0xFF, 0x62]))
        let length = UInt32(command.count - 5).bigEndian
        withUnsafeBytes(of: length) { command.replaceSubrange(1..<5, with: $0) }

        let (harness, dispatcher, gui) = makeFeed()
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: command)
        let held = try #require(gui.subagentPeekState.metadata.pane)
        #expect(held.prompt == "a\u{FFFD}b")
        #expect(held.promptIsLossy)

        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: TranscriptWire.subagentPeek(.init(parentWindowID: 7, steps: [], pane: pane)))
        #expect(gui.subagentPeekState.metadata.pane?.promptIsLossy == false)
    }

    @Test("a pane Swift's retired decoder refused draws as the core committed it")
    func peekPaneDrawsAsCommitted() {
        let rect = Wire.SubagentPeek.Rect(row: 0, col: 0, width: 10, height: 5)
        // The index names no sibling, which Swift's decoder refused as a malformed frame; the core commits it.
        let pane = Wire.SubagentPeek.Pane(
            windowID: 8, parentRect: rect, peekRect: rect, token: "one", parent: "Parent", title: "Child",
            state: 1, elapsed: "", index: 4, siblings: [], brief: "", result: "", prompt: "",
            cursorRow: 0, cursorColumn: 0, flags: 0, notice: ""
        )
        let (harness, dispatcher, gui) = makeFeed()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: TranscriptWire.subagentPeek(
            Wire.SubagentPeek(parentWindowID: 7, steps: [], pane: pane)
        ))
        #expect(results == [.applied(generation: 1, frameSeq: 1)])
        #expect(gui.subagentPeekState.metadata.pane == pane)
    }

    @Test("a replacement connection closes the peek and empties its child transcript before its first keyframe, which sends no peek")
    func replacementConnectionClosesPeek() {
        let rect = Wire.SubagentPeek.Rect(row: 1, col: 2, width: 40, height: 20)
        let pane = Wire.SubagentPeek.Pane(
            windowID: 8, parentRect: rect, peekRect: rect, token: "child", parent: "Parent", title: "Child",
            state: 1, elapsed: "2s", index: 1, siblings: [.init(token: "child", title: "Child", state: 1)],
            brief: "Brief", result: "", prompt: "draft", cursorRow: 0, cursorColumn: 5, flags: 0x07, notice: ""
        )
        let open = Wire.SubagentPeek(parentWindowID: 7, steps: [.init(entryID: 1, token: "child", label: "Started", report: "r")], pane: pane)
        let (harness, dispatcher, gui) = makeFeed()
        let peekState = gui.subagentPeekState
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, coreOnly: TranscriptWire.subagentPeek(open)
            + TranscriptWire.peekTranscript(.fullReplace, epoch: 3, [assistant(1, "child says")]))
        #expect(peekState.metadata == open && peekState.transcript.messages.count == 1)

        dispatcher.replaceConnection(with: 2)
        #expect(peekState.metadata == .empty)
        #expect(peekState.transcript.messages.isEmpty)

        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, connectionID: 2)
        #expect(results == [.applied(generation: 1, frameSeq: 1)])
        #expect(peekState.metadata == .empty)
        #expect(peekState.transcript.messages.isEmpty)

        // The new connection's own peek and child transcript publish as on a fresh connection.
        harness.send(CoreFrameHarness.delta(frameSeq: 2, base: 1), to: dispatcher, coreOnly: TranscriptWire.subagentPeek(open)
            + TranscriptWire.peekTranscript(.fullReplace, epoch: 1, [assistant(5, "new child")]), connectionID: 2)
        #expect(peekState.metadata == open)
        #expect(peekState.transcript.messages.map(\.id) == [5])
    }

    @Test("the chunked entry list matches an array under trims, tail cuts and appends across chunk boundaries")
    func entryListMatchesArray() {
        var generator = SystemRandomNumberGenerator()
        var list = CoreTranscriptEntries<ChatMessageEntry>()
        var model: [ChatMessageEntry] = []
        var nextID = 1
        for _ in 0..<300 {
            let trimFront = model.isEmpty ? 0 : Int.random(in: 0...min(model.count, 3), using: &generator)
            let kept = Int.random(in: max(0, model.count - trimFront - 2)...(model.count - trimFront), using: &generator)
            let added = (0..<Int.random(in: 0...(Bool.random(using: &generator) ? 3 : 150), using: &generator)).map { _ in
                defer { nextID += 1 }
                return user(nextID, "m\(nextID)")
            }
            list = list.slice(trimFront: trimFront, kept: kept)
            list.append(added)
            model = Array(model[trimFront..<(trimFront + kept)]) + added
            #expect(list.count == model.count)
            if list.count != model.count { return }
        }
        #expect((0..<model.count).allSatisfy { list[$0].id == model[$0].id })
    }
}
