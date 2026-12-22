import Foundation
import MingaProtocol
@testable import MingaUI
import Testing

@Suite("Agent transcript focus and rail toggle baseline")
struct AgentTranscriptFocusTests {
    private static func sampleMessages() -> [ChatMessageEntry] {
        [
            .user(id: 1, text: "Check files"),
            .thinking(id: 2, text: "Reading", collapsed: true, durationMs: 300),
            .toolCall(
                id: 3,
                name: "read_file",
                summary: "a.ex",
                status: 1,
                isError: false,
                collapsed: true,
                autoApprovedScope: 0,
                durationMs: 50,
                result: "",
                previewKind: 0,
                previewLines: []
            ),
            .assistant(id: 4, text: "Done"),
        ]
    }

    @Test("First observed railToggleGen establishes baseline without toggling, and increments toggle once")
    @MainActor func railToggleBaselineAndIncrement() {
        let state = AgentChatState(visible: true, model: "test-model")
        let messages = Self.sampleMessages()
        state.publishTranscript(AgentTranscriptMessages(entries: messages), epoch: 1, truncated: false)
        let segmentation = AgentTranscriptSegmentation.build(
            state.messages,
            peekState: nil,
            showWorkingTail: false
        )

        // First observation (gen 3 on connect) only sets baseline.
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 2, railToggleGen: 3)
        #expect(!state.applyPendingRailToggle(in: segmentation.segments, messages: state.messages))
        #expect(state.railChoices(firstMessageID: 2).foldOverride == nil)

        // Same generation does not toggle.
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 2, railToggleGen: 3)
        #expect(!state.applyPendingRailToggle(in: segmentation.segments, messages: state.messages))

        // Strictly increasing generation toggles the targeted rail open (default is folded).
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 2, railToggleGen: 4)
        #expect(state.applyPendingRailToggle(in: segmentation.segments, messages: state.messages))
        #expect(state.railChoices(firstMessageID: 2).foldOverride == false)

        // Another increment toggles it back closed.
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 2, railToggleGen: 5)
        #expect(state.applyPendingRailToggle(in: segmentation.segments, messages: state.messages))
        #expect(state.railChoices(firstMessageID: 2).foldOverride == true)

        // Zero entry id advances baseline without toggling.
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 6)
        #expect(!state.applyPendingRailToggle(in: segmentation.segments, messages: state.messages))
        #expect(state.railChoices(firstMessageID: 2).foldOverride == true)
    }

    @Test("Epoch change and hide reset railToggleGen baseline and focus state")
    @MainActor func epochChangeAndHideResetState() {
        let state = AgentChatState(visible: true, model: "test-model")
        let messages = Self.sampleMessages()
        state.publishTranscript(AgentTranscriptMessages(entries: messages), epoch: 1, truncated: false)
        let seg1 = AgentTranscriptSegmentation.build(
            state.messages,
            peekState: nil,
            showWorkingTail: false
        )

        state.setTranscriptFocus(entryID: 2, blockIndex: 1, railToggleEntryID: 2, railToggleGen: 2)
        #expect(!state.applyPendingRailToggle(in: seg1.segments, messages: state.messages))

        // Switch conversation (epoch 2): next observation (even gen 10) is only a baseline.
        state.publishTranscript(AgentTranscriptMessages(entries: messages), epoch: 2, truncated: false)
        let seg2 = AgentTranscriptSegmentation.build(
            state.messages,
            peekState: nil,
            showWorkingTail: false
        )
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 2, railToggleGen: 10)
        #expect(!state.applyPendingRailToggle(in: seg2.segments, messages: state.messages))
        #expect(state.railChoices(firstMessageID: 2).foldOverride == nil)

        // hide() clears focus fields and baseline.
        state.hide()
        #expect(state.focusedEntryID == 0)
        #expect(state.focusedBlockIndex == -1)
        #expect(state.railToggleEntryID == 0)
        #expect(state.railToggleGen == 0)
    }

    @Test("Focusing the latest navigable item keeps or resumes auto-follow instead of pausing it")
    @MainActor func latestItemFocusPreservesOrResumesAutoFollow() {
        let messages: [ChatMessageEntry] = [
            .user(id: 1, text: "Check"),
            .assistant(id: 2, text: "Two blocks:\n```elixir\n:one\n```\n```elixir\n:two\n```"),
        ]
        let transcript = AgentTranscriptMessages(entries: messages)
        let seg = AgentTranscriptSegmentation.build(transcript, peekState: nil, showWorkingTail: false)

        let latest = AgentTranscriptSegmentation.latestNavigableTarget(in: seg.segments, messages: transcript)
        #expect(latest?.entryID == 2)
        #expect(latest?.blockIndex == 1)

        #expect(
            AgentTranscriptSegmentation.focusScrollDecision(
                entryID: 2, blockIndex: 1, following: true, in: seg.segments, messages: transcript
            ) == .keepFollowing
        )
        #expect(
            AgentTranscriptSegmentation.focusScrollDecision(
                entryID: 2, blockIndex: 1, following: false, in: seg.segments, messages: transcript
            ) == .resumeFollowAndScrollToBottom
        )
        // Earlier item (or earlier block of latest reply) pauses auto-follow and centers.
        #expect(
            AgentTranscriptSegmentation.focusScrollDecision(
                entryID: 2, blockIndex: 0, following: true, in: seg.segments, messages: transcript
            ) == .pauseFollowAndCenter
        )
        #expect(
            AgentTranscriptSegmentation.focusScrollDecision(
                entryID: 1, blockIndex: -1, following: true, in: seg.segments, messages: transcript
            ) == .pauseFollowAndCenter
        )
    }
}
