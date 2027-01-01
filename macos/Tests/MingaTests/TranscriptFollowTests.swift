import CoreGraphics
@testable import MingaUI
import Testing

@Suite("Transcript follow")
@MainActor
struct TranscriptFollowTests {
    private func geometry(offset: CGFloat, visible: CGFloat = 600, content: CGFloat, rows: Int = 20) -> TranscriptScrollGeometry {
        TranscriptScrollGeometry(offsetY: offset, visibleHeight: visible, contentHeight: content, rowCount: rows)
    }

    /// Replays the frames a scroll view reports and returns whether the view still follows and how often it was asked to catch up.
    private func replay(_ frames: [(geometry: TranscriptScrollGeometry, turnActive: Bool)]) -> (following: Bool, catchUps: Int) {
        var following = true
        var catchUps = 0
        for (old, new) in zip(frames, frames.dropFirst()) {
            switch TranscriptFollow.decide(following: following, turnActive: new.turnActive, from: old.geometry, to: new.geometry) {
            case .following(let catchUp):
                following = true
                if catchUp { catchUps += 1 }
            case .holding:
                following = false
            }
        }
        return (following, catchUps)
    }

    @Test("text that grows while Minga works never stops the follow, however much lands in one frame", arguments: [10, 51, 300, 5_000] as [CGFloat])
    func streamingGrowthKeepsFollowing(growth: CGFloat) {
        let before = geometry(offset: 1_400, content: 2_000)
        let after = geometry(offset: 1_400, content: 2_000 + growth)

        let decision = TranscriptFollow.decide(following: true, turnActive: true, from: before, to: after)

        #expect(decision == .following(catchUp: growth > TranscriptFollow.bottomSlack))
    }

    @Test("stop a turn, send again, the reply starts: the view still follows")
    func followSurvivesAStoppedTurnAndANewReply() {
        // No scroll by the user. The turn is stopped, so nothing is running when the new prompt lands as a new row. The view animates toward it; the reply's first row and its first lines land before the animation ends, and the animation ends at the old bottom.
        let result = replay([
            (geometry(offset: 1_400, content: 2_000, rows: 20), false),
            (geometry(offset: 1_400, content: 2_070, rows: 21), false),
            (geometry(offset: 1_430, content: 2_070, rows: 21), false),
            (geometry(offset: 1_450, content: 2_130, rows: 22), true),
            (geometry(offset: 1_460, content: 2_250, rows: 22), true),
            (geometry(offset: 1_470, content: 2_250, rows: 22), true),
        ])

        #expect(result.following)
        // The new prompt, the reply's first row and its growth each ask the view to scroll to the new bottom.
        #expect(result.catchUps == 3)
    }

    @Test("a view on its way to the bottom is not a view you scrolled away")
    func catchingUpKeepsFollowing() {
        // Mid-animation frames: far from the bottom, moving down, nothing new.
        let before = geometry(offset: 1_400, content: 2_300)
        let after = geometry(offset: 1_500, content: 2_300)

        for turnActive in [true, false] {
            #expect(TranscriptFollow.decide(following: true, turnActive: turnActive, from: before, to: after) == .following(catchUp: false))
        }
    }

    @Test("scrolling up away from the bottom stops the follow, even while output arrives")
    func scrollingUpHolds() {
        let before = geometry(offset: 1_400, content: 2_000)

        for turnActive in [true, false] {
            #expect(TranscriptFollow.decide(following: true, turnActive: turnActive, from: before, to: geometry(offset: 1_200, content: 2_000)) == .holding)
            #expect(TranscriptFollow.decide(following: true, turnActive: turnActive, from: before, to: geometry(offset: 1_200, content: 2_300, rows: 21)) == .holding)
        }
    }

    @Test("a slow scroll up, one point at a time, stops the follow as soon as it leaves the bottom")
    func slowScrollUpHolds() {
        var following = true
        var previous = geometry(offset: 1_400, content: 2_000)

        for offset in stride(from: CGFloat(1_399), through: 1_000, by: -1) {
            let next = geometry(offset: offset, content: 2_000)
            following = TranscriptFollow.decide(following: following, turnActive: false, from: previous, to: next) != .holding
            previous = next
            #expect(following == (next.distanceFromBottom <= TranscriptFollow.bottomSlack))
        }

        // Output that arrives now does not pull the view back to the bottom.
        let grown = geometry(offset: 1_000, content: 2_300, rows: 21)
        #expect(TranscriptFollow.decide(following: following, turnActive: true, from: previous, to: grown) == .holding)
    }

    @Test("a scroll that stays near the bottom keeps following")
    func smallScrollKeepsFollowing() {
        let before = geometry(offset: 1_400, content: 2_000)
        let after = geometry(offset: 1_360, content: 2_000)

        #expect(TranscriptFollow.decide(following: true, turnActive: false, from: before, to: after) == .following(catchUp: false))
    }

    @Test("a held view stays held while output arrives, and follows again at the bottom")
    func holdingStaysUntilTheBottom() {
        let held = geometry(offset: 800, content: 2_000)

        #expect(TranscriptFollow.decide(following: false, turnActive: true, from: held, to: geometry(offset: 800, content: 2_400, rows: 21)) == .holding)
        #expect(TranscriptFollow.decide(following: false, turnActive: true, from: held, to: geometry(offset: 900, content: 2_000)) == .holding)
        #expect(TranscriptFollow.decide(following: false, turnActive: false, from: held, to: geometry(offset: 1_390, content: 2_000)) == .following(catchUp: false))
    }

    @Test("opening a tool step while nothing runs holds the view and offers Follow output")
    func idleGrowthOfAnExistingRowHolds() {
        let before = geometry(offset: 1_400, content: 2_000)
        let after = geometry(offset: 1_400, content: 2_300)

        #expect(TranscriptFollow.decide(following: true, turnActive: false, from: before, to: after) == .holding)
    }

    @Test("a new row follows even when nothing runs yet")
    func newRowFollowsWhileIdle() {
        let before = geometry(offset: 1_400, content: 2_000, rows: 20)
        let after = geometry(offset: 1_400, content: 2_070, rows: 21)

        #expect(TranscriptFollow.decide(following: true, turnActive: false, from: before, to: after) == .following(catchUp: true))
    }

    @Test("a new row shorter than bottom slack still catches up so it stays visible above the composer")
    func smallNewRowCatchesUp() {
        let before = geometry(offset: 1_400, visible: 600, content: 2_000, rows: 20)
        let after = geometry(offset: 1_400, visible: 600, content: 2_038, rows: 21)

        #expect(TranscriptFollow.decide(following: true, turnActive: false, from: before, to: after) == .following(catchUp: true))
        #expect(TranscriptFollow.decide(following: true, turnActive: true, from: before, to: after) == .following(catchUp: true))
        // When already holding far from the bottom, a small new row keeps holding.
        #expect(TranscriptFollow.decide(following: false, turnActive: false, from: geometry(offset: 1_200, visible: 600, content: 2_000, rows: 20), to: geometry(offset: 1_200, visible: 600, content: 2_038, rows: 21)) == .holding)
    }

    @Test("deliberate jump to prompt holds reading position even while crossing bottom slack without scroll input")
    func jumpToPromptHoldsWhileCrossingBottomSlack() {
        // Reproduces clicking Jump to prompt from the bottom of a long reply:
        // programmatic scroll reports allowUpwardHold=false and crosses bottom slack before leaving it.
        let atBottom = geometry(offset: 1_400, visible: 600, content: 2_000, rows: 42)
        let leavingBottom = geometry(offset: 1_360, visible: 600, content: 2_000, rows: 42)
        let atPrompt = geometry(offset: 200, visible: 600, content: 2_000, rows: 42)

        #expect(TranscriptFollow.decide(
            following: false, turnActive: false, allowUpwardHold: false, holdingForNavigation: true,
            from: atBottom, to: leavingBottom
        ) == .holding)
        #expect(TranscriptFollow.decide(
            following: true, turnActive: true, allowUpwardHold: false, holdingForNavigation: true,
            from: atBottom, to: leavingBottom
        ) == .holding)
        #expect(TranscriptFollow.decide(
            following: false, turnActive: false, allowUpwardHold: false, holdingForNavigation: true,
            from: leavingBottom, to: atPrompt
        ) == .holding)
        // Once settled at the prompt, holding continues without the navigation flag.
        #expect(TranscriptFollow.decide(
            following: false, turnActive: true, allowUpwardHold: false, holdingForNavigation: false,
            from: atPrompt, to: geometry(offset: 200, visible: 600, content: 2_200, rows: 43)
        ) == .holding)
    }

    @Test("a layout-driven upward offset shift without scroll input catches up instead of falsely holding")
    func layoutDrivenUpwardShiftKeepsFollowing() {
        // Reproduces live minga-drive trace where SwiftUI shifted offsetY from 375 -> 318
        // with visibleHeight=440, contentHeight=815, turnActive=false and no scroll input.
        let before = geometry(offset: 375, visible: 440, content: 815, rows: 9)
        let after = geometry(offset: 318, visible: 440, content: 815, rows: 9)

        #expect(TranscriptFollow.decide(following: true, turnActive: false, allowUpwardHold: false, from: before, to: after) == .following(catchUp: true))
        // When user scroll input is active, the exact same geometry holds reading position.
        #expect(TranscriptFollow.decide(following: true, turnActive: false, allowUpwardHold: true, from: before, to: after) == .holding)
        // If already holding, an idle layout shift stays held.
        #expect(TranscriptFollow.decide(following: false, turnActive: false, allowUpwardHold: false, from: before, to: after) == .holding)
    }

    @Test("a view that gets shorter while following catches up")
    func shrinkingViewCatchesUp() {
        // The composer grows by several lines and takes the room from the transcript.
        let before = geometry(offset: 1_400, visible: 600, content: 2_000)
        let after = geometry(offset: 1_400, visible: 520, content: 2_000)

        #expect(TranscriptFollow.decide(following: true, turnActive: false, from: before, to: after) == .following(catchUp: true))
    }

    @Test("a small composer growth within bottom slack still catches up so the last line stays visible")
    func smallShrinkingViewCatchesUp() {
        let before = geometry(offset: 1_400, visible: 600, content: 2_000)
        let after = geometry(offset: 1_400, visible: 562, content: 2_000)

        #expect(TranscriptFollow.decide(following: true, turnActive: false, from: before, to: after) == .following(catchUp: true))
        // When already holding far from the bottom, composer growth does not yank the reader back down.
        #expect(TranscriptFollow.decide(following: false, turnActive: false, from: geometry(offset: 1_200, visible: 600, content: 2_000), to: geometry(offset: 1_200, visible: 562, content: 2_000)) == .holding)
        // Short conversations stay put with no catch-up needed.
        #expect(TranscriptFollow.decide(following: true, turnActive: false, from: geometry(offset: 0, visible: 600, content: 200), to: geometry(offset: 0, visible: 562, content: 200)) == .following(catchUp: false))
    }

    @Test("a conversation shorter than the view always follows")
    func shortConversationFollows() {
        let before = geometry(offset: 0, content: 200, rows: 2)
        let after = geometry(offset: 0, content: 400, rows: 2)

        #expect(TranscriptFollow.decide(following: false, turnActive: false, from: before, to: after) == .following(catchUp: false))
        #expect(TranscriptFollow.decide(following: true, turnActive: true, from: before, to: after) == .following(catchUp: false))
    }

    @Test("an overflowed transcript that overshoots past its bottom recovers while following")
    func overshootRecoversWhileFollowing() {
        let before = geometry(offset: 1_400, visible: 600, content: 2_000, rows: 20)
        let overshot = geometry(offset: 1_520, visible: 600, content: 2_000, rows: 20)

        #expect(TranscriptFollow.decide(following: true, turnActive: true, from: before, to: overshot) == .following(catchUp: true))
        #expect(TranscriptFollow.decide(following: true, turnActive: false, from: before, to: overshot) == .following(catchUp: true))
    }

    @Test("negative distanceFromBottom past overshootThreshold snaps back when not rubber-banding, while ignoring rounding jitter and active rubber-banding")
    func negativeDistanceOvershootAndRubberBand() {
        let atBottom = geometry(offset: 1_400, visible: 600, content: 2_000, rows: 20)
        let roundingJitter = geometry(offset: 1_402, visible: 600, content: 2_000, rows: 20)
        let smallOvershoot = geometry(offset: 1_412, visible: 600, content: 2_000, rows: 20)

        #expect(!TranscriptFollow.isBottomOvershoot(atBottom, isRubberBanding: false))
        #expect(!TranscriptFollow.isBottomOvershoot(roundingJitter, isRubberBanding: false))
        #expect(TranscriptFollow.decide(following: true, turnActive: true, from: atBottom, to: roundingJitter) == .following(catchUp: false))

        #expect(smallOvershoot.distanceFromBottom == -12)
        #expect(TranscriptFollow.isBottomOvershoot(smallOvershoot, isRubberBanding: false))
        #expect(TranscriptFollow.decide(following: true, turnActive: true, from: atBottom, to: smallOvershoot) == .following(catchUp: true))

        // Active trackpad rubber-banding does not trigger programmatic snap-back mid-gesture, then snaps back once released if still overshot.
        #expect(!TranscriptFollow.isBottomOvershoot(smallOvershoot, isRubberBanding: true))
        #expect(TranscriptFollow.decide(following: true, turnActive: true, isRubberBanding: true, from: atBottom, to: smallOvershoot) == .following(catchUp: false))
        #expect(TranscriptFollow.decide(following: true, turnActive: true, isRubberBanding: false, from: smallOvershoot, to: smallOvershoot) == .following(catchUp: true))
    }

    @Test("rail collapse shrinking content shorter than the viewport still recovers from positive offset overshoot")
    func railCollapseShorterThanViewportRecoversFromOvershoot() {
        let expandedAtBottom = geometry(offset: 1_400, visible: 600, content: 2_000, rows: 24)
        let collapsedStuckPastEnd = geometry(offset: 1_400, visible: 600, content: 450, rows: 25)
        let settledShort = geometry(offset: 0, visible: 600, content: 450, rows: 25)

        #expect(collapsedStuckPastEnd.bottomOvershoot == 1_400)
        #expect(TranscriptFollow.isBottomOvershoot(collapsedStuckPastEnd, isRubberBanding: false))
        #expect(TranscriptFollow.decide(following: true, turnActive: true, from: expandedAtBottom, to: collapsedStuckPastEnd) == .following(catchUp: true))
        #expect(!TranscriptFollow.isBottomOvershoot(settledShort, isRubberBanding: false))
        #expect(TranscriptFollow.decide(following: true, turnActive: true, from: collapsedStuckPastEnd, to: settledShort) == .following(catchUp: false))
    }

    @Test("rapid streaming and rail-collapse geometry sequence recovers without falsely holding")
    func rapidStreamingAndRailCollapseSequence() {
        let result = replay([
            (geometry(offset: 900, visible: 600, content: 1_500, rows: 12), true),
            (geometry(offset: 900, visible: 600, content: 2_100, rows: 18), true),
            (geometry(offset: 1_500, visible: 600, content: 2_100, rows: 18), true),
            (geometry(offset: 2_000, visible: 600, content: 2_600, rows: 22), true),
            // Live rail collapses as prose begins: content shrinks from 2600 to 1900 while offsetY is still 2000.
            (geometry(offset: 2_000, visible: 600, content: 1_900, rows: 23), true),
            // Non-animated snap-back pulls offsetY up from 2000 to 1300; must not trigger upward-scroll hold.
            (geometry(offset: 1_300, visible: 600, content: 1_900, rows: 23), true),
            // Streaming prose continues growing cleanly.
            (geometry(offset: 1_300, visible: 600, content: 2_080, rows: 23), true),
            (geometry(offset: 1_480, visible: 600, content: 2_080, rows: 23), false),
        ])

        #expect(result.following)
        #expect(result.catchUps == 3)
    }

    @Test("overshoot while holding snaps back unless deliberate navigation holds position")
    func overshootWhileHoldingVsDeliberateNavigation() {
        let scrolledNearEnd = geometry(offset: 1_300, visible: 600, content: 2_000, rows: 20)
        let shrunkPastOffset = geometry(offset: 1_300, visible: 600, content: 1_500, rows: 20)

        #expect(TranscriptFollow.decide(following: false, turnActive: false, from: scrolledNearEnd, to: shrunkPastOffset) == .following(catchUp: true))
        #expect(TranscriptFollow.decide(following: false, turnActive: false, holdingForNavigation: true, from: scrolledNearEnd, to: shrunkPastOffset) == .holding)
    }

    @Test("resuming follow across unmaterialized lazy rows catches up instead of holding mid-transcript")
    func resumingFollowMaterializesLazyRowsAndCatchesUp() {
        // Turn already finished while scrolled at the top; clicking Follow output moves downward and LazyVStack expands contentHeight as skipped rows materialize.
        let atTop = geometry(offset: 0, visible: 600, content: 2_000, rows: 40)
        let midJump = geometry(offset: 1_400, visible: 600, content: 3_600, rows: 40)
        let laidOutAfterJump = geometry(offset: 1_400, visible: 600, content: 4_200, rows: 40)

        #expect(TranscriptFollow.decide(following: true, turnActive: false, from: atTop, to: midJump) == .following(catchUp: true))
        #expect(TranscriptFollow.decide(following: true, turnActive: false, jumpingToBottom: true, from: midJump, to: laidOutAfterJump) == .following(catchUp: true))
        // Without an active jump or downward scroll, idle growth (opening a tool step) still holds.
        #expect(TranscriptFollow.decide(following: true, turnActive: false, jumpingToBottom: false, from: midJump, to: laidOutAfterJump) == .holding)
    }
}

@Suite("Transcript hover gate")
@MainActor
struct TranscriptHoverGateTests {
    @Test("parked pointer stays quiet as rows pass during automatic movement and reveals after moving on a settled row")
    func parkedPointerSuppressedDuringAutoScroll() {
        var gate = TranscriptHoverGate<Int>()

        // User deliberately moves pointer over settled row 1.
        let initialMove = gate.pointerMoved(to: CGPoint(x: 400, y: 300))
        #expect(!initialMove)
        let enteredRow1 = gate.setUserHovered(1, hovering: true)
        #expect(enteredRow1)
        #expect(gate.displayedUserID == 1)

        // Automatic transcript movement clears displayed metadata immediately.
        let suppressed = gate.suppressForAutomaticMovement()
        #expect(suppressed)
        #expect(gate.displayedUserID == nil)
        #expect(gate.displayedReplyGroupIDs.isEmpty)

        // Passing rows fire onHover while pointer stays parked.
        let leftRow1 = gate.setUserHovered(1, hovering: false)
        let enteredRow2 = gate.setReplySegmentHovered(2, groupID: 2, hovering: true)
        let leftRow2 = gate.setReplySegmentHovered(2, groupID: 2, hovering: false)
        let enteredRow3 = gate.setUserHovered(3, hovering: true)
        #expect(!leftRow1)
        #expect(!enteredRow2)
        #expect(!leftRow2)
        #expect(!enteredRow3)
        #expect(gate.displayedUserID == nil)
        #expect(gate.displayedReplyGroupIDs.isEmpty)

        // Redundant pointer report at the same coordinate does not reveal metadata.
        let tinyJitter = gate.pointerMoved(to: CGPoint(x: 400.4, y: 300.2))
        #expect(!tinyJitter)
        #expect(gate.displayedUserID == nil)

        // Moving the pointer over settled row 3 reveals its metadata even without a new onHover(true).
        let movedOnSettled = gate.pointerMoved(to: CGPoint(x: 410, y: 300))
        #expect(movedOnSettled)
        #expect(gate.displayedUserID == 3)
    }

    @Test("reply segment hover stays grouped and clears on exit or reset")
    func replyGroupAndExitReset() {
        var gate = TranscriptHoverGate<Int>()

        let initialMove = gate.pointerMoved(to: CGPoint(x: 200, y: 150))
        #expect(!initialMove)
        let enteredSeg10 = gate.setReplySegmentHovered(10, groupID: 10, hovering: true)
        let enteredSeg11 = gate.setReplySegmentHovered(11, groupID: 10, hovering: true)
        #expect(enteredSeg10)
        #expect(!enteredSeg11)
        #expect(gate.displayedReplyGroupIDs == [10])

        // Moving from one segment of the same reply to another keeps the group pill visible.
        let leftSeg10 = gate.setReplySegmentHovered(10, groupID: 10, hovering: false)
        #expect(!leftSeg10)
        #expect(gate.displayedReplyGroupIDs == [10])

        // Leaving the transcript clears displayed and tracked hover and unsuppresses future entry.
        let suppressed = gate.suppressForAutomaticMovement()
        #expect(suppressed)
        #expect(gate.displayedReplyGroupIDs.isEmpty)
        let exited = gate.pointerExited()
        #expect(!exited)
        #expect(!gate.isSuppressed)

        // Re-entering over a settled reply reveals it immediately.
        let reentered = gate.pointerMoved(to: CGPoint(x: 250, y: 160))
        #expect(!reentered)
        let enteredSeg12 = gate.setReplySegmentHovered(12, groupID: 12, hovering: true)
        #expect(enteredSeg12)
        #expect(gate.displayedReplyGroupIDs == [12])

        // Reset clears everything when transcript epoch changes or hides.
        let didReset = gate.reset()
        #expect(didReset)
        #expect(gate.displayedReplyGroupIDs.isEmpty)
        #expect(gate.trackedReplySegments.isEmpty)
        #expect(gate.lastPointerLocation == nil)
    }

    @Test("automatic movement suppresses hover even when no pointer location was recorded yet")
    func suppressesBeforeFirstPointerMove() {
        var gate = TranscriptHoverGate<Int>()

        let suppressed = gate.suppressForAutomaticMovement()
        let enteredRow5 = gate.setUserHovered(5, hovering: true)
        #expect(!suppressed)
        #expect(!enteredRow5)
        #expect(gate.displayedUserID == nil)

        // Once the user moves the pointer onto the settled row, metadata appears.
        let moved = gate.pointerMoved(to: CGPoint(x: 300, y: 200))
        #expect(moved)
        #expect(gate.displayedUserID == 5)
    }

    @Test("automatic movement clears reply group pills and tracks unhover while suppressed")
    func clearsReplyAndTracksUnhoverWhileSuppressed() {
        var gate = TranscriptHoverGate<Int>()

        let initialMove = gate.pointerMoved(to: CGPoint(x: 300, y: 250))
        let enteredSeg20 = gate.setReplySegmentHovered(20, groupID: 20, hovering: true)
        #expect(!initialMove)
        #expect(enteredSeg20)
        #expect(gate.displayedReplyGroupIDs == [20])

        let suppressed = gate.suppressForAutomaticMovement()
        #expect(suppressed)
        #expect(gate.displayedReplyGroupIDs.isEmpty)

        // Row disappears / leaves under parked pointer while suppressed.
        let leftSeg20 = gate.setReplySegmentHovered(20, groupID: 20, hovering: false)
        let movedAfterLeave = gate.pointerMoved(to: CGPoint(x: 315, y: 250))
        #expect(!leftSeg20)
        #expect(!movedAfterLeave)
        #expect(gate.displayedReplyGroupIDs.isEmpty)
    }
}
