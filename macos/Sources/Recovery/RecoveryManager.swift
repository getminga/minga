/// Detects frontend-to-BEAM stalls and presents a native recovery dialog.
///
/// The macOS frontend keeps accepting keyboard events even when the BEAM stops
/// reading from its port. If key events have been sent and no frame has
/// committed (`commit_frame`) for a few seconds, Ctrl-G becomes an explicit
/// recovery gesture.

import AppKit
import Darwin
import Foundation

package struct OutboundConnectionState {
    package private(set) var currentID: UInt64?
    private var nextID: UInt64 = 0
    private var failedCurrentConnection = false

    package init() {}

    package mutating func issueID() -> UInt64 {
        nextID &+= 1
        return nextID
    }

    package mutating func install(id: UInt64) {
        currentID = id
        failedCurrentConnection = false
    }

    /// Retires callbacks from a terminal connection without accepting them as new failures.
    package mutating func retire() {
        currentID = nil
        failedCurrentConnection = true
    }

    package mutating func acceptFailure(for id: UInt64) -> Bool {
        guard currentID == id, !failedCurrentConnection else { return false }
        failedCurrentConnection = true
        return true
    }

    package func isCurrent(_ id: UInt64) -> Bool {
        currentID == id
    }
}

@MainActor
package final class RecoveryManager {
    package enum TransportFailureDecision: Equatable {
        case restart
        case quit
    }

    package typealias TransportFailurePresenter = @MainActor (
        _ message: String,
        _ canRestart: Bool,
        _ completion: @escaping @MainActor (TransportFailureDecision) -> Void
    ) -> @MainActor () -> Void

    @MainActor
    package final class TransportFailureAlertPresentation {
        private enum State: Equatable {
            case pending
            case presenting
            case finished
        }

        package let alert = NSAlert()
        private var state = State.pending

        package init() {}

        package func beginPresentation() -> Bool {
            guard state == .pending else { return false }
            state = .presenting
            return true
        }

        package func finish() -> Bool {
            guard state == .presenting else { return false }
            state = .finished
            return true
        }

        package func dismiss() {
            switch state {
            case .pending:
                state = .finished
            case .presenting:
                state = .finished
                NSApp.abortModal()
                alert.window.orderOut(nil)
            case .finished:
                break
            }
        }
    }

    private let timeoutSeconds: CFTimeInterval
    private let restartAction: @MainActor () -> Void
    private let transportFailurePresenter: TransportFailurePresenter
    private let quitAction: @MainActor () -> Void

    private(set) var lastFramePresentedTime: CFAbsoluteTime
    package private(set) var keysSinceLastRender: Int = 0
    package private(set) var isShowingAlert: Bool = false
    package private(set) var transportFailureMessage: String?
    private var isShowingTransportFailure = false
    private var dismissTransportFailurePresentation: (@MainActor () -> Void)?

    package init(
        timeoutSeconds: CFTimeInterval = 3.0,
        restartAction: @escaping @MainActor () -> Void = RecoveryManager.sendRestartSignalToParent,
        transportFailurePresenter: @escaping TransportFailurePresenter = RecoveryManager.presentTransportFailureAlert,
        quitAction: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.restartAction = restartAction
        self.transportFailurePresenter = transportFailurePresenter
        self.quitAction = quitAction
        self.lastFramePresentedTime = CFAbsoluteTimeGetCurrent()
    }

    /// Records that a frame committed (`commit_frame`) and presented.
    package func onRenderReceived() {
        lastFramePresentedTime = CFAbsoluteTimeGetCurrent()
        keysSinceLastRender = 0
        isShowingAlert = false
    }

    /// Records that a key event was sent to the BEAM.
    package func onKeySent() {
        keysSinceLastRender += 1
    }

    /// Returns true when user input is pending and the BEAM has not rendered within the timeout.
    package func isUnresponsive(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        keysSinceLastRender > 0 && now - lastFramePresentedTime > timeoutSeconds
    }

    /// Handles Ctrl-G. Returns true when the recovery gesture was consumed.
    @discardableResult
    func handleCtrlG() -> Bool {
        guard isUnresponsive() else { return false }
        guard !isShowingAlert else { return true }
        showRecoveryAlert()
        return true
    }

    /// Presents the recovery surface after the BEAM child process has exited and
    /// automatic restart gave up.
    ///
    /// Non-blocking by contract: the alert is scheduled on the next main-actor
    /// turn, so the caller (the process manager's termination handler) returns
    /// immediately and the main actor is never blocked by the termination path
    /// (#2698). The alert itself remains fully interactive and quittable.
    package func presentEditorCoreStopped(onRestart: @escaping @MainActor () -> Void) {
        guard !isShowingAlert else { return }
        isShowingAlert = true

        Task { @MainActor in
            defer { self.isShowingAlert = false }

            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Editor Core Stopped"
            alert.informativeText = "The Minga editor core exited and could not be restarted automatically. Restart it to continue editing, or quit Minga."
            alert.addButton(withTitle: "Restart Editor")
            alert.addButton(withTitle: "Quit Minga")

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                onRestart()
            default:
                NSApp.terminate(nil)
            }
        }
    }

    /// Presents one actionable recovery choice for a terminal outbound transport.
    /// The failure stays latched until AppDelegate installs a replacement connection.
    package func presentTransportFailure(
        message: String,
        restartAction: (@MainActor () -> Void)?
    ) {
        guard !isShowingTransportFailure else { return }
        transportFailureMessage = message
        isShowingAlert = true
        isShowingTransportFailure = true

        dismissTransportFailurePresentation = transportFailurePresenter(
            message,
            restartAction != nil
        ) { [weak self] decision in
            guard let self, self.transportFailureMessage != nil else { return }
            self.dismissTransportFailurePresentation = nil
            self.isShowingAlert = false
            self.isShowingTransportFailure = false
            switch decision {
            case .restart:
                if let restartAction {
                    restartAction()
                } else {
                    self.quitAction()
                }
            case .quit:
                self.quitAction()
            }
        }
    }

    /// Clears only recoverable transport state after a replacement connection is installed.
    package func transportDidReconnect() {
        dismissTransportFailurePresentation?()
        dismissTransportFailurePresentation = nil
        transportFailureMessage = nil
        if isShowingTransportFailure {
            isShowingTransportFailure = false
            isShowingAlert = false
        }
    }

    /// Test helper for deterministic timeout checks.
    package func setLastFramePresentedTimeForTesting(_ time: CFAbsoluteTime) {
        lastFramePresentedTime = time
    }

    private func showRecoveryAlert() {
        isShowingAlert = true
        defer { isShowingAlert = false }

        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Editor Unresponsive"
        alert.informativeText = "Minga has sent input to the editor core, but no render response has arrived. You can restart the editor core while preserving buffers, quit Minga, or wait for it to recover."
        alert.addButton(withTitle: "Restart Editor")
        alert.addButton(withTitle: "Quit Minga")
        alert.addButton(withTitle: "Wait")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            restartAction()
        case .alertSecondButtonReturn:
            NSApp.terminate(nil)
        default:
            break
        }
    }

    package static func sendRestartSignalToParent() {
        let parentPid = getppid()
        guard parentPid > 1 else { return }
        kill(parentPid, SIGUSR2)
    }

    package static func presentTransportFailureAlert(
        message: String,
        canRestart: Bool,
        completion: @escaping @MainActor (TransportFailureDecision) -> Void
    ) -> @MainActor () -> Void {
        let presentation = TransportFailureAlertPresentation()
        Task { @MainActor in
            guard presentation.beginPresentation() else { return }
            let alert = presentation.alert
            alert.alertStyle = .critical
            alert.messageText = "Editor Connection Failed"
            alert.informativeText = transportFailureInformativeText(
                message: message,
                canRestart: canRestart
            )
            if canRestart {
                alert.addButton(withTitle: "Restart Editor")
                alert.addButton(withTitle: "Quit Minga")
                let decision: TransportFailureDecision = alert.runModal() == .alertFirstButtonReturn ? .restart : .quit
                if presentation.finish() { completion(decision) }
            } else {
                alert.addButton(withTitle: "Quit Minga")
                _ = alert.runModal()
                if presentation.finish() { completion(.quit) }
            }
        }
        return { presentation.dismiss() }
    }

    package nonisolated static func transportFailureInformativeText(
        message: String,
        canRestart: Bool
    ) -> String {
        let unsavedWarning = "Unsaved changes may be lost. Only the latest autosave or swap can recover them."
        guard !canRestart else { return message + " " + unsavedWarning }
        return message + " " + unsavedWarning + " Quit Minga, then relaunch it."
    }
}
