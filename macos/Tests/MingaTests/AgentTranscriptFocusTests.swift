import Foundation
import MingaProtocol
@testable import MingaUI
import Testing
import ViewInspector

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

    @Test("Folding the subagent brief hides only the kickoff prompt, not later messages")
    @MainActor func foldedSubagentBriefKeepsFollowUps() {
        let messages = AgentTranscriptMessages(entries: Self.sampleMessages() + [
            .user(id: 5, text: "Check one more file"),
            .assistant(id: 6, text: "No problems found."),
        ])

        let folded = AgentTranscriptSegmentation.build(messages, peekState: nil, showWorkingTail: false, kickoffPrompt: "Check files")
        let expanded = AgentTranscriptSegmentation.build(messages, peekState: nil, showWorkingTail: false)

        #expect(!folded.segments.contains { $0.id == .message(1) })
        #expect(expanded.segments.contains { $0.id == .message(1) })
        #expect(folded.segments.contains { $0.id == .message(5) })
        #expect(folded.segments.contains { $0.id == .message(6) })
    }

    @Test("A follow-up sent after a rejected kickoff remains visible")
    @MainActor func absentKickoffKeepsFirstUserMessage() {
        let messages = AgentTranscriptMessages(entries: [
            .user(id: 1, text: "Check one more file"),
            .assistant(id: 2, text: "No problems found."),
        ])

        let result = AgentTranscriptSegmentation.build(messages, peekState: nil, showWorkingTail: false, kickoffPrompt: "Check files")
        #expect(result.segments.contains { $0.id == .message(1) })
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

    @Test("Focusing a code card pauses auto-follow and centers even on the latest reply")
    @MainActor func latestItemFocusPreservesOrResumesAutoFollow() {
        let messages: [ChatMessageEntry] = [
            .user(id: 1, text: "Check"),
            .assistant(id: 2, text: "Two blocks:\n```elixir\n:one\n```\n```elixir\n:two\n```\nTrailing explanation"),
        ]
        let transcript = AgentTranscriptMessages(entries: messages)
        let seg = AgentTranscriptSegmentation.build(transcript, peekState: nil, showWorkingTail: false)

        let latest = AgentTranscriptSegmentation.latestNavigableTarget(in: seg.segments, messages: transcript)
        #expect(latest?.entryID == 2)
        #expect(latest?.blockIndex == 1)

        // Code cards pause auto-follow and center so trailing prose never pushes them offscreen.
        #expect(
            AgentTranscriptSegmentation.focusScrollDecision(
                entryID: 2, blockIndex: 1, following: true, in: seg.segments, messages: transcript
            ) == .pauseFollowAndCenter
        )
        #expect(
            AgentTranscriptSegmentation.focusScrollDecision(
                entryID: 2, blockIndex: 1, following: false, in: seg.segments, messages: transcript
            ) == .pauseFollowAndCenter
        )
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

        // Latest non-code item (user prompt or prose-only reply) still keeps or resumes auto-follow.
        let userTail = AgentTranscriptMessages(entries: [
            .assistant(id: 1, text: "Done"),
            .user(id: 2, text: "Follow-up"),
        ])
        let userTailSeg = AgentTranscriptSegmentation.build(userTail, peekState: nil, showWorkingTail: false)
        #expect(
            AgentTranscriptSegmentation.focusScrollDecision(
                entryID: 2, blockIndex: -1, following: true, in: userTailSeg.segments, messages: userTail
            ) == .keepFollowing
        )
        #expect(
            AgentTranscriptSegmentation.focusScrollDecision(
                entryID: 2, blockIndex: -1, following: false, in: userTailSeg.segments, messages: userTail
            ) == .resumeFollowAndScrollToBottom
        )
    }

    @Test("scrollGen establishes baseline, coalesces jumps to one execution, and resets on epoch change and hide")
    @MainActor func scrollCommandBaselineCoalescingAndReset() {
        let state = AgentChatState(visible: true, model: "test-model")
        let messages = Self.sampleMessages()
        state.publishTranscript(AgentTranscriptMessages(entries: messages), epoch: 1, truncated: false)

        // First observation establishes baseline without scrolling.
        state.setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 1, scrollGen: 4)
        #expect(state.consumePendingScrollCommand() == nil)

        // Equal or lower generation does not execute.
        state.setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 1, scrollGen: 4)
        #expect(state.consumePendingScrollCommand() == nil)
        state.setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 2, scrollGen: 3)
        #expect(state.consumePendingScrollCommand() == nil)

        // Coalesced jump (gen + 2) executes the latest command once and advances baseline.
        state.setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 3, scrollGen: 6)
        #expect(state.consumePendingScrollCommand() == .bottom)
        #expect(state.consumePendingScrollCommand() == nil)

        // Unknown / none command byte advances baseline without executing.
        state.setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 0, scrollGen: 7)
        #expect(state.consumePendingScrollCommand() == nil)
        state.setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 99, scrollGen: 8)
        #expect(state.consumePendingScrollCommand() == nil)

        // Epoch change resets baseline: next observation (even gen 20) only establishes baseline.
        state.publishTranscript(AgentTranscriptMessages(entries: messages), epoch: 2, truncated: false)
        state.setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 4, scrollGen: 20)
        #expect(state.consumePendingScrollCommand() == nil)
        state.setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 4, scrollGen: 21)
        #expect(state.consumePendingScrollCommand() == .top)

        // hide() clears scrollCmd, scrollGen, and baseline.
        state.hide()
        #expect(state.scrollCmd == 0)
        #expect(state.scrollGen == 0)
        state.setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 2, scrollGen: 5)
        #expect(state.consumePendingScrollCommand() == nil)
    }

    @Test("Center item selection prefers a fenced code block inside a long reply and falls back to nearest item on gaps")
    func centerNavigableItemSelection() {
        let frames: [AgentTranscriptSegmentation.NavigableItemFrame] = [
            .init(entryID: 1, blockIndex: -1, minY: -200, maxY: -120),
            .init(entryID: 2, blockIndex: -1, minY: -80, maxY: 320),
            .init(entryID: 2, blockIndex: 0, minY: 60, maxY: 140),
            .init(entryID: 2, blockIndex: 1, minY: 220, maxY: 300),
        ]
        // Viewport height 200 -> centerY 100 intersects reply 2 and code block 0; prefers code block 0.
        let codeHit = AgentTranscriptSegmentation.selectCenterNavigableItem(frames: frames, viewportHeight: 200)
        #expect(codeHit?.entryID == 2)
        #expect(codeHit?.blockIndex == 0)

        // Viewport height 360 -> centerY 180 intersects only reply 2 prose between code blocks.
        let proseHit = AgentTranscriptSegmentation.selectCenterNavigableItem(frames: frames, viewportHeight: 360)
        #expect(proseHit?.entryID == 2)
        #expect(proseHit?.blockIndex == -1)

        // Center lands in gap between entry 3 (maxY 40) and entry 4 (minY 120): pick nearest.
        let gapFrames: [AgentTranscriptSegmentation.NavigableItemFrame] = [
            .init(entryID: 3, blockIndex: -1, minY: 0, maxY: 40),
            .init(entryID: 4, blockIndex: -1, minY: 120, maxY: 200),
        ]
        let nearTop = AgentTranscriptSegmentation.selectCenterNavigableItem(frames: gapFrames, viewportHeight: 140)
        #expect(nearTop?.entryID == 3)
        #expect(nearTop?.blockIndex == -1)

        let nearBottom = AgentTranscriptSegmentation.selectCenterNavigableItem(frames: gapFrames, viewportHeight: 180)
        #expect(nearBottom?.entryID == 4)
        #expect(nearBottom?.blockIndex == -1)

        #expect(AgentTranscriptSegmentation.selectCenterNavigableItem(frames: [], viewportHeight: 200) == nil)
        #expect(AgentTranscriptSegmentation.selectCenterNavigableItem(frames: frames, viewportHeight: 0) == nil)
    }

    @Test("Scroll command marker skips duplicate focus scroll for the same commit and clears afterwards")
    func scrollCommandSuppressesMatchingFocusScrollOnce() {
        let first = AgentTranscriptSegmentation.FocusedTranscriptTarget(entryID: 1, blockIndex: -1)
        let second = AgentTranscriptSegmentation.FocusedTranscriptTarget(entryID: 2, blockIndex: 0)
        let empty = AgentTranscriptSegmentation.FocusedTranscriptTarget(entryID: 0, blockIndex: -1)

        // Same target emitted with gg/G skips focus-centering once and consumes the marker.
        var handled: AgentTranscriptSegmentation.FocusedTranscriptTarget? = first
        #expect(AgentTranscriptSegmentation.shouldSkipFocusScroll(target: first, handledByScrollCommand: &handled))
        #expect(handled == nil)

        // Subsequent focus change to the same target scrolls normally.
        #expect(!AgentTranscriptSegmentation.shouldSkipFocusScroll(target: first, handledByScrollCommand: &handled))

        // Different target clears stale marker and still scrolls.
        handled = first
        #expect(!AgentTranscriptSegmentation.shouldSkipFocusScroll(target: second, handledByScrollCommand: &handled))
        #expect(handled == nil)

        // Empty target always skips and clears any marker.
        handled = first
        #expect(AgentTranscriptSegmentation.shouldSkipFocusScroll(target: empty, handledByScrollCommand: &handled))
        #expect(handled == nil)
    }

    @Test("First scroll command and za toggle fire immediately after epoch change even when generations match")
    @MainActor func firstScrollAndRailToggleFireAfterEpochChangeWithMatchingGens() {
        let state = AgentChatState(visible: true, model: "test-model")
        let messages = Self.sampleMessages()
        state.publishTranscript(AgentTranscriptMessages(entries: messages), epoch: 1, truncated: false)
        let seg1 = AgentTranscriptSegmentation.build(state.messages, peekState: nil, showWorkingTail: false)

        // Establish baselines on epoch 1.
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 2, railToggleGen: 5, scrollCmd: 1, scrollGen: 5)
        #expect(state.consumePendingScrollCommand() == nil)
        #expect(!state.applyPendingRailToggle(in: seg1.segments, messages: state.messages))

        // Switch conversation (epoch 2). Even without the view calling consume/apply on the first
        // commit, setTranscriptFocus records the baseline at the same gen numbers (5, 5).
        state.publishTranscript(AgentTranscriptMessages(entries: messages), epoch: 2, truncated: false)
        let seg2 = AgentTranscriptSegmentation.build(state.messages, peekState: nil, showWorkingTail: false)
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 5, scrollCmd: 0, scrollGen: 5)
        let scrollRevBefore = state.pendingScrollCommandRevision
        let railRevBefore = state.pendingRailToggleRevision

        // Increment both by 1: BOTH the first scroll command and the first za rail toggle must fire immediately.
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 2, railToggleGen: 6, scrollCmd: 4, scrollGen: 6)
        #expect(state.pendingScrollCommandRevision == scrollRevBefore + 1)
        #expect(state.pendingRailToggleRevision == railRevBefore + 1)
        #expect(state.consumePendingScrollCommand() == .top)
        #expect(state.applyPendingRailToggle(in: seg2.segments, messages: state.messages))
        #expect(state.railChoices(firstMessageID: 2).foldOverride == false)

        // hide() clears baselines and pending commands AFTER resetting focus fields so reopening never replays.
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 2, railToggleGen: 7, scrollCmd: 3, scrollGen: 7)
        state.hide()
        #expect(state.consumePendingScrollCommand() == nil)
        #expect(!state.applyPendingRailToggle(in: seg2.segments, messages: state.messages))
        state.publishTranscript(AgentTranscriptMessages(entries: messages), epoch: 3, truncated: false)
        state.setTranscriptFocus(entryID: 2, blockIndex: -1, railToggleEntryID: 2, railToggleGen: 1, scrollCmd: 2, scrollGen: 1)
        #expect(state.consumePendingScrollCommand() == nil)
        #expect(!state.applyPendingRailToggle(in: seg2.segments, messages: state.messages))
    }

    @Test("Search targets on earlier replies, code blocks, rails, and system notices pause follow and center")
    @MainActor func searchTargetsScrollAndFocusCleanly() {
        let messages: [ChatMessageEntry] = [
            .user(id: 1, text: "Find needle"),
            .thinking(id: 2, text: "Inspecting", collapsed: true, durationMs: 50),
            .system(id: 3, text: "System notice: needle", isError: false),
            .assistant(id: 4, text: "Reply\n```elixir\n:needle\n```"),
            .user(id: 5, text: "Latest prompt"),
        ]
        let transcript = AgentTranscriptMessages(entries: messages)
        let seg = AgentTranscriptSegmentation.build(transcript, peekState: nil, showWorkingTail: false)

        for (entryID, blockIndex) in [(UInt32(1), Int32(-1)), (2, -1), (3, -1), (4, 0)] {
            #expect(
                AgentTranscriptSegmentation.focusScrollDecision(
                    entryID: entryID,
                    blockIndex: blockIndex,
                    following: true,
                    in: seg.segments,
                    messages: transcript
                ) == .pauseFollowAndCenter
            )
        }

        // Wrapping to the latest item resumes auto-follow and scrolls to bottom when paused.
        #expect(
            AgentTranscriptSegmentation.focusScrollDecision(
                entryID: 5,
                blockIndex: -1,
                following: false,
                in: seg.segments,
                messages: transcript
            ) == .resumeFollowAndScrollToBottom
        )
    }

    @Test("Segment ID resolution and milestone focus match .rail, .message, and any member of a collapsed .milestoneGroup")
    @MainActor func milestoneGroupResolutionAndMultiMemberFocus() {
        let messages: [ChatMessageEntry] = [
            .user(id: 1, text: "Run check"),
            .thinking(id: 2, text: "Thinking", collapsed: true, durationMs: 50),
            .system(id: 3, text: "Stopped", isError: false),
            .system(id: 4, text: "Switched provider", isError: false),
            .assistant(id: 5, text: "Done"),
        ]
        let transcript = AgentTranscriptMessages(entries: messages)
        let seg = AgentTranscriptSegmentation.build(transcript, peekState: nil, showWorkingTail: false)

        // Activity rail uses .rail(2), user/assistant use .message(id), and BOTH system entries resolve to .milestoneGroup(3).
        #expect(AgentTranscriptSegmentation.scrollSegmentID(forEntryID: 1, in: seg.segments) == .message(1))
        #expect(AgentTranscriptSegmentation.scrollSegmentID(forEntryID: 2, in: seg.segments) == .rail(2))
        #expect(AgentTranscriptSegmentation.scrollSegmentID(forEntryID: 3, in: seg.segments) == .milestoneGroup(3))
        #expect(AgentTranscriptSegmentation.scrollSegmentID(forEntryID: 4, in: seg.segments) == .milestoneGroup(3))
        #expect(AgentTranscriptSegmentation.scrollSegmentID(forEntryID: 5, in: seg.segments) == .message(5))

        guard let milestoneSeg = seg.segments.first(where: { $0.id == .milestoneGroup(3) }),
              case .milestoneGroup(_, let memberIDs, _) = milestoneSeg.kind else {
            Issue.record("Expected collapsed .milestoneGroup segment")
            return
        }
        #expect(memberIDs == [3, 4])
        #expect(AgentTranscriptSegmentation.isMilestoneGroupFocused(memberIDs: memberIDs, target: .init(entryID: 3, blockIndex: -1)))
        #expect(AgentTranscriptSegmentation.isMilestoneGroupFocused(memberIDs: memberIDs, target: .init(entryID: 4, blockIndex: -1)))
        #expect(!AgentTranscriptSegmentation.isMilestoneGroupFocused(memberIDs: memberIDs, target: .init(entryID: 5, blockIndex: -1)))
        #expect(!AgentTranscriptSegmentation.isMilestoneGroupFocused(memberIDs: memberIDs, target: .init(entryID: 4, blockIndex: 0)))
        #expect(!AgentTranscriptSegmentation.isMilestoneGroupFocused(memberIDs: memberIDs, target: .init(entryID: 0, blockIndex: -1)))
    }

    @Test("Clearing transcript focus restores pre-focus manual scroll anchor whenever saved and composer is unfocused")
    func preFocusAnchorRestoreRules() {
        let zero = AgentTranscriptSegmentation.FocusedTranscriptTarget(entryID: 0, blockIndex: -1)
        let match = AgentTranscriptSegmentation.FocusedTranscriptTarget(entryID: 10, blockIndex: -1)

        #expect(AgentTranscriptSegmentation.shouldRestorePreFocus(from: match, to: zero, inputFocused: false, hasSavedPreFocus: true))
        #expect(!AgentTranscriptSegmentation.shouldRestorePreFocus(from: match, to: zero, inputFocused: false, hasSavedPreFocus: false))
        #expect(!AgentTranscriptSegmentation.shouldRestorePreFocus(from: match, to: zero, inputFocused: true, hasSavedPreFocus: true))
        #expect(!AgentTranscriptSegmentation.shouldRestorePreFocus(from: zero, to: zero, inputFocused: false, hasSavedPreFocus: true))
        #expect(!AgentTranscriptSegmentation.shouldRestorePreFocus(from: match, to: .init(entryID: 12, blockIndex: -1), inputFocused: false, hasSavedPreFocus: true))
    }

    @MainActor
    @Test("AgentStyledBlock joins multi-line code blocks and blank lines into one AttributedString with newlines")
    func styledBlockJoinsMultilineCode() {
        let lines: [[Wire.StyledTextRun]] = [
            [Wire.StyledTextRun(text: "defmodule Demo do", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: true, italic: false, underline: false, code: false, linkURL: nil)],
            [],
            [Wire.StyledTextRun(text: "  def ok, do: :ok", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil)],
            [Wire.StyledTextRun(text: "end", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: true, italic: false, underline: false, code: false, linkURL: nil)],
        ]
        let combined = AgentStyledBlock.buildMonospacedBlock(
            lines,
            baseFontSize: Typography.Step.body.rawValue,
            theme: ThemeColors(),
            softenProse: false
        )
        #expect(String(combined.characters) == "defmodule Demo do\n\n  def ok, do: :ok\nend")
    }

    @MainActor
    @Test("Code card Copy/Apply buttons and focused metadata strip emit exact transcript commands")
    func codeCardButtonsAndMetaStripEmitCommands() throws {
        let state = AgentChatState()
        state.visible = true
        state.model = "claude-sonnet-4"
        state.status = .idle
        let codeNoTarget = Wire.AgentMarkdownBlock(
            id: 1,
            kind: .codeBlock,
            flags: 0x01,
            lines: [
                [Wire.StyledTextRun(text: "IO.puts(:one)", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil)],
            ],
            level: 0, indent: 0, ordered: false, ordinal: 0, height: 1,
            language: "elixir", label: "Elixir", targetPath: "", capabilityFlags: 1
        )
        let codeWithTarget = Wire.AgentMarkdownBlock(
            id: 2,
            kind: .codeBlock,
            flags: 0x01,
            lines: [
                [Wire.StyledTextRun(text: "defmodule Demo do", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil)],
                [Wire.StyledTextRun(text: "  def ok, do: :ok", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil)],
                [Wire.StyledTextRun(text: "end", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil)],
            ],
            level: 0, indent: 0, ordered: false, ordinal: 0, height: 1,
            language: "elixir", label: "Elixir", targetPath: "lib/demo.ex", capabilityFlags: 1
        )
        state.publishTranscript(AgentTranscriptMessages(entries: [.assistantMarkdown(id: 42, blocks: [codeNoTarget, codeWithTarget])]), epoch: 7, truncated: false)
        state.setTranscriptFocus(entryID: 42, blockIndex: 1, railToggleEntryID: 0, railToggleGen: 0)

        var actions: [AgentChatView.Action] = []
        let view = AgentConversationList(state: state) { actions.append($0) }
        let buttons = try view.inspect().findAll(ViewType.Button.self)
        let labels = buttons.compactMap { try? $0.accessibilityLabel().string() }
        // Card 0 has Copy only (no Apply); Card 1 has Apply + Copy + 4 focused metadata strip buttons
        // (ViewThatFits keeps both wide and narrow strip candidates in the inspected hierarchy).
        #expect(labels.filter { $0 == "Copy code block" }.count == 4)
        #expect(labels.filter { $0 == "Apply code block" }.count == 3)
        #expect(labels.filter { $0 == "Copy reply" }.count == 2)
        #expect(labels.filter { $0 == "Compose" }.count == 2)

        for btn in buttons {
            let label = (try? btn.accessibilityLabel().string()) ?? ""
            if ["Copy code block", "Apply code block", "Copy reply", "Compose"].contains(label) {
                try btn.tap()
            }
        }
        #expect(actions == [
            .executeCommand(name: "agent_copy_code_block:7:42:0"),
            .executeCommand(name: "agent_apply_code_block:7:42:1"),
            .executeCommand(name: "agent_copy_code_block:7:42:1"),
            .executeCommand(name: "agent_copy_code_block:7:42:1"),
            .executeCommand(name: "agent_apply_code_block:7:42:1"),
            .executeCommand(name: "agent_copy_message:7:42"),
            .executeCommand(name: "agent_focus_input"),
            .executeCommand(name: "agent_copy_code_block:7:42:1"),
            .executeCommand(name: "agent_apply_code_block:7:42:1"),
            .executeCommand(name: "agent_copy_message:7:42"),
            .executeCommand(name: "agent_focus_input"),
        ])
    }
}
