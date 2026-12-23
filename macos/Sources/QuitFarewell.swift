import Foundation

/// Sequences the farewell (docs/design/surfaces.md, "Quitting"): the modeline says "Ciao." and the window fades as soon as the editor core approves the quit, while the core is still exiting.
///
/// The app closes once both the farewell and the core are done, so a slow core exit happens behind a window that has already gone instead of one that looks frozen. An approval that is withdrawn, because the core restarted or its connection broke, brings the window back. So does a core that is still running long after the fade, because an app must not stay open without a window.
@MainActor
package final class QuitFarewell {
    private enum State {
        case idle
        case showing
        case finished
    }

    /// How long the line shows when Reduce Motion skips the fade.
    package static let stillDuration: TimeInterval = 0.3
    /// How long the faded window may wait for the core. It exceeds the 5 seconds a supervisor gives each worker to stop.
    package static let coreExitLimit: TimeInterval = 10

    private let fadeDuration: () -> TimeInterval
    private let show: () -> Bool
    private let fade: (TimeInterval) -> Void
    private let restore: () -> Void
    private let schedule: (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void
    private var state = State.idle
    /// Retires the timers of a cancelled farewell.
    private var attempt: UInt64 = 0
    private var completions: [() -> Void] = []

    /// `show` puts the line in the modeline and returns whether there is a visible window to say it in. `restore` undoes `show` and `fade`.
    package init(
        fadeDuration: @escaping () -> TimeInterval,
        show: @escaping () -> Bool,
        fade: @escaping (TimeInterval) -> Void,
        restore: @escaping () -> Void,
        schedule: @escaping (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void = QuitFarewell.afterDelay
    ) {
        self.fadeDuration = fadeDuration
        self.show = show
        self.fade = fade
        self.restore = restore
        self.schedule = schedule
    }

    /// Starts the farewell. A repeated call joins the one already showing.
    package func begin() {
        guard state == .idle else { return }
        guard show() else { return }
        state = .showing
        attempt &+= 1
        let current = attempt
        let fadeTime = fadeDuration()
        // The fade starts with the line, so the window responds to the quit at once.
        if fadeTime > 0 { fade(fadeTime) }
        schedule(fadeTime > 0 ? fadeTime : Self.stillDuration) { [weak self] in
            guard let self, self.isShowing(current) else { return }
            self.finish()
        }
    }

    /// Runs `completion` after the farewell, starting one if none began. Without a visible window it runs at once.
    package func complete(then completion: @escaping () -> Void) {
        begin()
        if state == .showing {
            completions.append(completion)
        } else {
            // Retires the core exit limit: the app is closing.
            attempt &+= 1
            completion()
        }
    }

    /// Brings the window back after an approved quit was withdrawn.
    package func cancel() {
        guard state != .idle else { return }
        state = .idle
        completions.removeAll()
        restore()
    }

    private func isShowing(_ candidate: UInt64) -> Bool {
        state == .showing && attempt == candidate
    }

    private func finish() {
        state = .finished
        let pending = completions
        completions.removeAll()
        guard pending.isEmpty else { return pending.forEach { $0() } }
        let current = attempt
        schedule(Self.coreExitLimit) { [weak self] in
            guard let self, self.state == .finished, self.attempt == current else { return }
            self.cancel()
        }
    }

    /// The delays use the native run loop so they also run inside AppKit's terminateLater wait.
    package nonisolated static func afterDelay(_ delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
            MainRunLoopAction(action).enqueue()
        }
    }
}
