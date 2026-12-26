import Foundation
import Observation
@testable import MingaUI
import Testing

@Suite("FeedbackState", .timeLimit(.minutes(1)))
struct FeedbackStateTests {

    // MARK: - isInflight detection

    @Test("detects inflight from ellipsis suffix")
    func inflightEllipsis() {
        #expect(FeedbackState.isInflight("Formatting…"))
        #expect(FeedbackState.isInflight("Finding references…"))
        #expect(FeedbackState.isInflight("Renaming…"))
    }

    @Test("detects inflight with cancel hint")
    func inflightCancelHint() {
        #expect(FeedbackState.isInflight("Formatting… [Esc to cancel]"))
    }

    @Test("non-inflight messages")
    func notInflight() {
        #expect(!FeedbackState.isInflight("Formatted"))
        #expect(!FeedbackState.isInflight("Format error: LSP request failed"))
        #expect(!FeedbackState.isInflight(""))
    }

    // MARK: - Pending state

    @Test("isPending set synchronously on inflight message")
    @MainActor func pendingSetSync() {
        let state = FeedbackState()
        state.update(message: "Formatting…")
        #expect(state.isPending)
        #expect(!state.showingSpinner)
    }

    @Test("isPending cleared on non-inflight message")
    @MainActor func pendingCleared() {
        let state = FeedbackState()
        state.update(message: "Formatting…")
        #expect(state.isPending)
        state.update(message: "Formatted")
        #expect(!state.isPending)
    }

    @Test("duplicate message does not reset state")
    @MainActor func duplicateIgnored() {
        let state = FeedbackState()
        state.update(message: "Formatting…")
        let wasPending = state.isPending
        state.update(message: "Formatting…")
        #expect(state.isPending == wasPending)
    }

    // MARK: - Cancel

    @Test("cancel clears all state immediately")
    @MainActor func cancelClears() {
        let state = FeedbackState()
        state.update(message: "Formatting…")
        #expect(state.isPending)
        state.cancel()
        #expect(!state.isPending)
        #expect(!state.showingSpinner)
    }

    // MARK: - Threshold constants

    @Test("spinner delay matches D4a contract")
    func spinnerDelay() {
        #expect(FeedbackState.spinnerDelay == .milliseconds(100))
    }

    @Test("spinner hold matches D4a contract")
    func spinnerHold() {
        #expect(FeedbackState.spinnerHold == .milliseconds(500))
    }

    @Test("success dwell matches D4a contract")
    func successDwell() {
        #expect(FeedbackState.successDwell == .milliseconds(1_500))
    }

    // MARK: - Async spinner behavior

    @MainActor
    private func advanceToSpinnerChange(_ state: FeedbackState, clock: ManualClock, by duration: Duration) async {
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { continuation.finish() }
        withObservationTracking {
            _ = state.showingSpinner
        } onChange: {
            continuation.yield(())
        }
        clock.advance(by: duration)
        var observed = changes.makeAsyncIterator()
        _ = await observed.next()
    }

    @Test("spinner appears after delay threshold")
    @MainActor func spinnerAppearsAfterDelay() async throws {
        let clock = ManualClock()
        let state = FeedbackState(clock: clock)
        state.update(message: "Formatting…")
        await clock.waitForSleepers(1)
        clock.advance(by: .milliseconds(99))
        try #require(clock.sleeperCount == 1)
        #expect(!state.showingSpinner)
        await advanceToSpinnerChange(state, clock: clock, by: .milliseconds(1))
        #expect(state.showingSpinner)
    }

    @Test("spinner holds after fast completion then clears")
    @MainActor func spinnerHoldsAfterCompletion() async throws {
        let clock = ManualClock()
        let state = FeedbackState(clock: clock)
        state.update(message: "Formatting…")
        await clock.waitForSleepers(1)
        await advanceToSpinnerChange(state, clock: clock, by: .milliseconds(100))
        clock.advance(by: .milliseconds(200))
        state.update(message: "Formatted")
        await clock.waitForSleepers(1)
        clock.advance(by: .milliseconds(299))
        try #require(clock.sleeperCount == 1)
        #expect(state.showingSpinner)
        await advanceToSpinnerChange(state, clock: clock, by: .milliseconds(1))
        #expect(!state.showingSpinner)
    }

    @Test("fast completion prevents spinner from appearing")
    @MainActor func fastCompletionPreventsSpinner() async {
        let clock = ManualClock()
        let state = FeedbackState(clock: clock)
        state.update(message: "Formatting…")
        await clock.waitForSleepers(1)
        state.update(message: "Formatted")
        #expect(clock.sleeperCount == 0, "Completion must cancel the delayed show")
        clock.advance(by: .seconds(1))
        #expect(!state.showingSpinner)
    }

    @Test("cancel during spinner hold clears immediately")
    @MainActor func cancelDuringSpinnerHold() async {
        let clock = ManualClock()
        let state = FeedbackState(clock: clock)
        state.update(message: "Formatting…")
        await clock.waitForSleepers(1)
        await advanceToSpinnerChange(state, clock: clock, by: .milliseconds(100))
        state.update(message: "Formatted")
        await clock.waitForSleepers(1)
        state.cancel()
        #expect(clock.sleeperCount == 0)
        #expect(!state.showingSpinner)
    }
}
