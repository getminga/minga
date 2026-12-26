import SwiftUI

@Observable
public final class FeedbackState {
    /// Starts with no feedback, using monotonic time for spinner deadlines.
    public convenience init() {
        self.init(clock: ContinuousClock())
    }

    /// Uses the supplied clock for both the delay and the minimum time on screen.
    package init<C: Clock<Duration>>(clock: C) {
        let origin = clock.now
        elapsed = { origin.duration(to: clock.now) }
        sleepUntil = { try await clock.sleep(until: origin.advanced(by: $0), tolerance: nil) }
    }

    public private(set) var isPending = false
    public private(set) var showingSpinner = false

    @ObservationIgnored private var showTask: Task<Void, Never>?
    @ObservationIgnored private var holdTask: Task<Void, Never>?
    @ObservationIgnored private var spinnerOnTime: Duration?
    @ObservationIgnored private var lastMessage = ""
    private let elapsed: () -> Duration
    private let sleepUntil: @Sendable (Duration) async throws -> Void

    nonisolated static let spinnerDelay: Duration = .milliseconds(100)
    nonisolated static let spinnerHold: Duration = .milliseconds(500)
    nonisolated static let successDwell: Duration = .milliseconds(1_500)

    public func update(message: String) {
        guard message != lastMessage else { return }
        lastMessage = message
        let pending = Self.isInflight(message)

        if pending {
            guard !isPending else { return }
            isPending = true
            holdTask?.cancel()
            holdTask = nil
            showTask?.cancel()
            let deadline = elapsed() + Self.spinnerDelay
            showTask = Task {
                try? await sleepUntil(deadline)
                guard !Task.isCancelled, isPending else { return }
                showingSpinner = true
                spinnerOnTime = elapsed()
            }
        } else {
            let wasSpinning = showingSpinner
            isPending = false
            showTask?.cancel()
            showTask = nil

            if wasSpinning {
                let deadline = (spinnerOnTime ?? elapsed()) + Self.spinnerHold
                if deadline > elapsed() {
                    holdTask?.cancel()
                    holdTask = Task {
                        try? await sleepUntil(deadline)
                        guard !Task.isCancelled else { return }
                        showingSpinner = false
                        spinnerOnTime = nil
                    }
                } else {
                    showingSpinner = false
                    spinnerOnTime = nil
                }
            }
        }
    }

    public func cancel() {
        isPending = false
        showingSpinner = false
        showTask?.cancel()
        holdTask?.cancel()
        showTask = nil
        holdTask = nil
        spinnerOnTime = nil
        lastMessage = ""
    }

    nonisolated static func isInflight(_ message: String) -> Bool {
        message.hasSuffix("…") || message.contains("… [")
    }
}
