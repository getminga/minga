import MingaCore
import MingaUI

/// Bounded waits for focus tests. Each wait observes the event a test depends on instead of counting scheduler turns,
/// and fails with a description of that event when it does not arrive in time.
@MainActor
enum FocusWait {
    static let timeout: Duration = .seconds(5)
    private static let pollInterval: Duration = .milliseconds(10)

    struct Timeout: Error, CustomStringConvertible {
        let description: String
    }

    /// Polls `condition`, sleeping between checks so the main run loop can process AppKit and SwiftUI work.
    static func until(
        _ event: String, timeout: Duration = timeout, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw Timeout(description: "Timed out after \(timeout) waiting for \(event)")
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    /// Awaits the policy's deferred reclaims until a full poll interval passes with no new reclaim scheduled.
    /// A reclaim that SwiftUI or AppKit work schedules during the settle is therefore awaited too.
    static func settle(_ policy: EditorFocusPolicy, timeout: Duration = timeout) async throws {
        let deadline = ContinuousClock.now + timeout
        await policy.deferredReclaimSettled()
        var observed = policy.deferredReclaimsScheduled
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: pollInterval)
            await policy.deferredReclaimSettled()
            let scheduled = policy.deferredReclaimsScheduled
            if scheduled == observed { return }
            observed = scheduled
        }
        throw Timeout(
            description: "Timed out after \(timeout) waiting for deferred focus reclaims to stop; \(observed) scheduled so far"
        )
    }
}
