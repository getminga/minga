/// Capacity-one, ordered delivery of inbound packets to the main actor.

import Foundation

/// An event the reader hands to the main actor, which records the actor hop it is about to make.
package protocol ProtocolHandoffEvent: Sendable {
    func recordingActorHop() -> Self
}

/// A single-producer/single-consumer admission handoff. The app hands `InboundPacket`s (`ProtocolEventHandoff`); it is generic so the protocol test harness can drive it with events of its own without linking the Rust core. The producer must own the sole slot before reading a payload. Admission stays reserved until consumption returns, so nested modal loops cannot reorder events and payload memory cannot accumulate behind the main actor.
package final class ProtocolHandoff<Event: ProtocolHandoffEvent>: @unchecked Sendable {
    // @unchecked: admission state is guarded by the NSCondition `condition`, which must wait (Mutex cannot), so the compiler cannot verify it.
    package let connectionID: UInt64
    private let consume: @MainActor @Sendable (Event) -> Void
    private let condition = NSCondition()
    private var slotOccupied = false
    private var blockedAdmissionCount = 0
    private var cancelled = false
    @MainActor private var keyCaptureDepth = 0
    @MainActor private var heldForKey: Event?

    package init(connectionID: UInt64 = 0, consume: @escaping @MainActor @Sendable (Event) -> Void) {
        self.connectionID = connectionID
        self.consume = consume
    }

    /// Blocks only for the one FIFO permit. Returns false after shutdown.
    package func acquireAdmission() -> Bool {
        condition.lock()
        while slotOccupied && !cancelled {
            blockedAdmissionCount += 1
            condition.broadcast()
            condition.wait()
            blockedAdmissionCount -= 1
        }
        guard !cancelled else {
            condition.unlock()
            return false
        }
        slotOccupied = true
        condition.broadcast()
        condition.unlock()
        return true
    }

    /// Releases admission after the consumer finishes applying the event.
    private func releaseAdmission() {
        condition.lock()
        slotOccupied = false
        condition.signal()
        condition.unlock()
    }

    /// Hands one packet to the main actor. Admission is released only after `consume` returns, so the core's commit, Swift's publication and the frame's effects all happen before the reader may read the next packet.
    @discardableResult
    package func deliver(_ event: Event) -> Event {
        let delivered = event.recordingActorHop()
        deliverEvent(delivered)
        return delivered
    }

    private func deliverEvent(_ event: Event) {
        MainRunLoopAction { [self] in consumeWhenAvailable(event) }.enqueue()
    }

    @MainActor
    private func consumeWhenAvailable(_ event: Event) {
        condition.lock()
        let shouldDeliver = !cancelled
        condition.unlock()
        guard shouldDeliver else { return }
        if keyCaptureDepth != 0 {
            heldForKey = event
            return
        }
        defer { releaseAdmission() }
        consume(event)
    }

    /// Keeps the existing single permit occupied if frame delivery reenters raw input.
    @MainActor
    package func beginKeyCapture() { keyCaptureDepth += 1 }

    /// Releases a held delivery on a later turn, after the captured key was enqueued.
    @MainActor
    package func endKeyCapture() {
        keyCaptureDepth -= 1
        guard keyCaptureDepth == 0, let event = heldForKey else { return }
        heldForKey = nil
        deliverEvent(event)
    }

    /// Wakes a blocked producer and retires queued delivery. Idempotent.
    package func cancel() {
        condition.lock()
        cancelled = true
        slotOccupied = false
        condition.broadcast()
        condition.unlock()
    }

    package func finish() { cancel() }

    /// Waits until the reader owns the sole slot. Tests use this to prove teardown while the pipe read is blocked.
    func waitForAdmissionOwnershipForTesting() {
        condition.lock()
        while !slotOccupied && !cancelled { condition.wait() }
        condition.unlock()
    }

    /// Waits until a producer is blocked behind the occupied slot. Tests use this to synchronize without sleeps.
    func waitForBlockedAdmissionForTesting() {
        condition.lock()
        while blockedAdmissionCount == 0 && !cancelled { condition.wait() }
        condition.unlock()
    }
}
