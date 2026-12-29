import Foundation
import MingaProtocol

/// Resolves process death, ordered protocol closure, and the application quit handshake for one connection.
@MainActor
package final class EditorCoreLifecycle {
    private enum State: Equatable {
        case connected
        case awaitingFirstFrame
        case startupTimedOut
        case awaitingProcessExit
        case awaitingProcessExitDuringStartup(timedOut: Bool)
        case awaitingQuitConfirmation
        case terminated
    }

    package enum FirstFrameDisposition {
        case committed
        case recovered
        case ignored
    }

    private let quitCoordinator: ApplicationQuitCoordinator
    private let processManager: BEAMProcessManager?
    private let retireConnection: () -> Void
    private let presentTransportFailure: (String) -> Void
    private let presentCoreStopped: () -> Void
    private let terminateApplication: () -> Void
    private let closureTimeout: TimeInterval
    private let startupTimeout: TimeInterval
    private var state = State.connected
    /// Unlike ordinary EOF, a terminal write or framing error is not a normal editor quit.
    private var terminalFailure: String?
    private var startupExit: String?
    private var readerClosed = false
    private var deadlineToken: UInt64?
    private var nextDeadlineToken: UInt64 = 0

    package init(
        quitCoordinator: ApplicationQuitCoordinator,
        processManager: BEAMProcessManager?,
        closureTimeout: TimeInterval = 2,
        startupTimeout: TimeInterval = 20,
        retireConnection: @escaping () -> Void,
        presentTransportFailure: @escaping (String) -> Void,
        presentCoreStopped: @escaping () -> Void,
        terminateApplication: @escaping () -> Void
    ) {
        self.quitCoordinator = quitCoordinator
        self.processManager = processManager
        self.closureTimeout = closureTimeout
        self.startupTimeout = startupTimeout
        self.retireConnection = retireConnection
        self.presentTransportFailure = presentTransportFailure
        self.presentCoreStopped = presentCoreStopped
        self.terminateApplication = terminateApplication
    }

    /// Probes may re-announce the grid, but never reverse closure or commit a frame.
    package var acceptsResetProbe: Bool {
        state == .connected || state == .awaitingFirstFrame || state == .startupTimedOut
    }

    private var startupHasTimedOut: Bool {
        state == .startupTimedOut || state == .awaitingProcessExitDuringStartup(timedOut: true)
    }

    private var isStarting: Bool {
        switch state {
        case .awaitingFirstFrame, .startupTimedOut, .awaitingProcessExitDuringStartup:
            return true
        case .connected, .awaitingProcessExit, .awaitingQuitConfirmation, .terminated:
            return false
        }
    }

    /// Keeps the startup wait bounded even if the peer leaves both pipes open.
    package func waitForFirstFrame(isReplacement: Bool = false, onTimeout: @escaping @MainActor @Sendable () -> Void) {
        guard state == .connected else { return }
        state = .awaitingFirstFrame
        scheduleDeadline(after: startupTimeout) { lifecycle in
            if isReplacement {
                lifecycle.failStartup(message: "The replacement editor core did not send its first frame in time.")
                return
            }
            lifecycle.state = .startupTimedOut
            lifecycle.quitCoordinator.startupDidFail()
            onTimeout()
        }
    }

    /// Does not complete startup when a transport failure has already won the race.
    package func firstFrameDidCommit() -> FirstFrameDisposition {
        switch state {
        case .awaitingFirstFrame, .startupTimedOut:
            let recovered = startupHasTimedOut
            deadlineToken = nil
            state = .connected
            processManager?.firstFrameCommitted()
            quitCoordinator.startupDidFinish()
            return recovered ? .recovered : .committed
        case .connected, .awaitingProcessExit, .awaitingProcessExitDuringStartup, .awaitingQuitConfirmation, .terminated:
            return .ignored
        }
    }

    /// Retires a startup connection before an explicit Quit or Retry.
    package func abandonStartup() {
        guard isStarting else { return }
        quitCoordinator.startupDidFail()
        stop()
        retireConnection()
    }

    /// Drains a final response even when the independent process callback arrived first.
    package func receive(_ response: ApplicationQuitResponse) {
        guard state != .terminated else { return }
        if let disposition = quitCoordinator.receive(response) {
            finishCoreTermination(disposition)
        }
    }

    /// Stops neither final reader delivery nor a pending quit when a writer fails before EOF.
    package func transportDidFail(message: String) {
        guard state != .terminated, state != .awaitingQuitConfirmation else { return }
        terminalFailure = terminalFailure ?? message
        waitForProcessExit(message: message)
    }

    /// EOF follows final response delivery. Bundle mode also waits for owned process death; dev mode has no separate process observer.
    /// A reader that stopped on bytes that were not a frame names them in the failure instead of reporting a plain closure.
    package func readerDidClose(_ disconnect: ProtocolReaderDisconnect = .closed) {
        guard state != .terminated else { return }
        if let disposition = quitCoordinator.transportDidDisconnect() {
            finishCoreTermination(disposition)
        } else if processManager != nil {
            let message = Self.closureMessage(disconnect, otherwise: "The editor core connection closed unexpectedly.")
            readerClosed = true
            if case .unexpectedOutput = disconnect { terminalFailure = message }
            if let startupExit {
                failStartup(message: terminalFailure ?? startupExit)
            } else {
                waitForProcessExit(message: message)
            }
        } else if isStarting {
            failStartup(message: Self.closureMessage(disconnect, otherwise: "The editor core connection closed before the first frame."))
        } else {
            let disposition = quitCoordinator.coreDidExit()
            finishCoreTermination(disposition)
            if disposition == .noPendingQuit { terminateApplication() }
        }
    }

    /// Claims startup failures and pending quits before the process manager applies its restart policy.
    package func coreDidExit(status: Int32) -> Bool {
        guard state != .terminated, state != .awaitingQuitConfirmation else { return true }
        if isStarting {
            let message = "The editor core exited before the first frame (status \(status))."
            if readerClosed {
                failStartup(message: terminalFailure ?? message)
            } else {
                // Exit can overtake the reader's diagnostic. Keep that connection's
                // ordered delivery alive until it closes or its existing deadline wins.
                startupExit = message
                waitForProcessExit(message: message)
            }
            return true
        }
        deadlineToken = nil
        let disposition = quitCoordinator.coreDidExit()
        if disposition == .awaitingConfirmation {
            state = .awaitingQuitConfirmation
            awaitCoreTermination(message: "The editor core exited before it confirmed quit.")
            return true
        }
        // Final writes can race an intentional quit or restart. The child's
        // explicit decision wins until we have actually retired its transport.
        if disposition == .noPendingQuit, let terminalFailure,
           status != BEAMProcessManager.quitExitCode, status != BEAMProcessManager.restartExitCode {
            failTransport(message: terminalFailure)
            return true
        }
        finishCoreTermination(disposition)
        return disposition != .noPendingQuit
    }

    /// Retires deadline callbacks and quit identity before the replacement starts delivering events.
    package func replaceConnection() {
        deadlineToken = nil
        state = .connected
        terminalFailure = nil
        startupExit = nil
        readerClosed = false
        quitCoordinator.replaceConnection()
    }

    /// Prevents queued deadlines or failures from reviving recovery during application termination.
    package func stop() {
        deadlineToken = nil
        state = .terminated
    }

    private nonisolated static let previewSeparator = " The output began: "

    nonisolated static func reportableReason(_ reason: String) -> String {
        guard let marker = reason.range(of: previewSeparator) else { return reason }
        return String(reason[..<marker.lowerBound])
    }

    private static func closureMessage(_ disconnect: ProtocolReaderDisconnect, otherwise message: String) -> String {
        switch disconnect {
        case .closed:
            return message
        case .unexpectedOutput(let preview):
            return "The editor core wrote unexpected output instead of a protocol frame, so the connection closed.\(previewSeparator)\"\(preview)\""
        }
    }

    private func finishCoreTermination(_ disposition: ApplicationQuitCoordinator.CoreExitDisposition) {
        guard disposition != .awaitingConfirmation else { return }
        stop()
        retireConnection()
        switch disposition {
        case .approvedTermination:
            processManager?.beginAppShutdown()
        case .cancelledTermination:
            if processManager != nil {
                presentCoreStopped()
            } else {
                presentTransportFailure("The editor core disconnected before it confirmed quit.")
            }
        case .noPendingQuit, .awaitingConfirmation:
            break
        }
    }

    private func waitForProcessExit(message: String) {
        if state == .awaitingFirstFrame { deadlineToken = nil }
        state = isStarting ? .awaitingProcessExitDuringStartup(timedOut: startupHasTimedOut) : .awaitingProcessExit
        awaitCoreTermination(message: message)
    }

    private func failStartup(message: String) {
        quitCoordinator.startupDidFail()
        processManager?.suppressStartupRestart()
        stop()
        retireConnection()
        presentTransportFailure(message)
    }

    private func failTransport(message: String) {
        stop()
        processManager?.retireFailedTransport()
        quitCoordinator.transportRecoveryDidExpire()
        retireConnection()
        presentTransportFailure(message)
    }

    private func awaitCoreTermination(message: String) {
        scheduleDeadline(after: closureTimeout) { lifecycle in
            if lifecycle.state == .awaitingQuitConfirmation,
               let disposition = lifecycle.quitCoordinator.transportDidDisconnect() {
                lifecycle.finishCoreTermination(disposition)
            } else if lifecycle.isStarting {
                lifecycle.failStartup(message: lifecycle.terminalFailure ?? lifecycle.startupExit ?? message)
            } else {
                lifecycle.failTransport(message: lifecycle.terminalFailure ?? message)
            }
        }
    }

    private func scheduleDeadline(
        after timeout: TimeInterval,
        action: @escaping @MainActor @Sendable (EditorCoreLifecycle) -> Void
    ) {
        guard deadlineToken == nil else { return }
        nextDeadlineToken &+= 1
        let token = nextDeadlineToken
        deadlineToken = token
        // Main-actor Tasks are not guaranteed to run in terminateLater's modal loop. Use the same native delivery path as protocol and process callbacks.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) { [weak self] in
            MainRunLoopAction {
                guard let self, self.deadlineToken == token else { return }
                self.deadlineToken = nil
                action(self)
            }.enqueue()
        }
    }
}
