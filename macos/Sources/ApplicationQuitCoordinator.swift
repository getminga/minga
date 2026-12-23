import AppKit
import MingaProtocol
import MingaRustCore

/// The decision values of `application_quit_decision` (Save, Discard, Cancel). The app no longer sends one, because Minga asks in its own quit prompt.
package enum ApplicationQuitDecision: UInt8, Sendable {
    case save = 0
    case discard = 1
    case cancel = 2
}

/// Maps one synchronous AppKit delegate callback to the correlated quit handshake.
@MainActor
package enum ApplicationTerminationPolicy {
    package static func reply(
        coreIsLive: Bool,
        waitingForFirstFrame: Bool = false,
        coordinator: ApplicationQuitCoordinator?
    ) -> NSApplication.TerminateReply {
        guard coreIsLive else { return .terminateNow }
        guard let coordinator else { return .terminateCancel }
        return coordinator.begin(waitingForFirstFrame: waitingForFirstFrame) == .pending ? .terminateLater : .terminateCancel
    }
}

/// Carries out the application quit handshake that `MingaCoreSession` runs.
///
/// Every quit transition (request identity, the core's answer, startup deferral, core exit, transport closure, connection replacement, and whether AppKit is still waiting) is decided in the shared Rust core. This type reports what happened and performs the returned directives with AppKit: it writes the request, answers `terminateLater`, quits the application, presents a failure, and restores focus. Dirty-buffer inventory and every save or discard decision remain authoritative on the BEAM.
///
/// AppKit waits in `terminateLater` while the core answers. When something is at stake the core answers Needs decision and asks in its own quit prompt; AppKit's modal termination loop does not let SwiftUI update that window, so the directives release AppKit and, if the core then quits, ask this type to quit the application itself.
@MainActor
package final class ApplicationQuitCoordinator {

    package typealias State = MingaQuitPhase
    package typealias CoreExitDisposition = MingaCoreExitDisposition

    package enum BeginDisposition: Equatable {
        case pending
        case rejected
    }

    /// The application's one core session, which owns the handshake for the application's lifetime.
    private let core: EditorCoreSession
    private let sendRequest: (UInt32) -> Bool
    private let replyToAppKit: (Bool) -> Void
    private let quitApplication: () -> Void
    private let beginFarewell: () -> Void
    private let cancelFarewell: () -> Void
    private let presentFailure: (String) -> Void
    private let restoreFocus: () -> Void

    package init(
        core: EditorCoreSession,
        sendRequest: @escaping (UInt32) -> Bool,
        replyToAppKit: @escaping (Bool) -> Void,
        quitApplication: @escaping () -> Void = {},
        beginFarewell: @escaping () -> Void = {},
        cancelFarewell: @escaping () -> Void = {},
        presentFailure: @escaping (String) -> Void,
        restoreFocus: @escaping () -> Void
    ) {
        self.core = core
        self.sendRequest = sendRequest
        self.replyToAppKit = replyToAppKit
        self.quitApplication = quitApplication
        self.beginFarewell = beginFarewell
        self.cancelFarewell = cancelFarewell
        self.presentFailure = presentFailure
        self.restoreFocus = restoreFocus
    }

    package var state: State {
        core.session.quitPhase()
    }

    /// Begins one request or reuses the request already pending with AppKit.
    package func begin(waitingForFirstFrame: Bool = false) -> BeginDisposition {
        let directives = perform(core.session.quitBegin(waitingForFirstFrame: waitingForFirstFrame))
        return directives.pending ? .pending : .rejected
    }

    /// The BEAM must not retain a quit request that startup recovery can cancel locally.
    package func startupDidFinish() {
        perform(core.session.quitStartupDidFinish())
    }

    /// Applies one response; returns the core-exit disposition it settles, or `nil`.
    @discardableResult
    package func receive(_ response: ApplicationQuitResponse) -> CoreExitDisposition? {
        guard let directives = core.session.quitReceive(
            requestID: response.requestID,
            outcome: response.outcome.rawValue,
            dirtyCount: response.dirtyCount,
            bufferName: response.bufferName,
            detail: response.detail
        ) else { return nil }
        let disposition = perform(directives).disposition
        // The core has approved and is exiting. AppKit still waits for that exit, but the user sees the quit now.
        if case .proceeding = state { beginFarewell() }
        return disposition
    }

    /// Completes AppKit termination only after the matching core actually exits.
    package func coreDidExit() -> CoreExitDisposition {
        perform(core.session.quitCoreDidExit()).disposition ?? .noPendingQuit
    }

    /// Rejects every pending response from an old transport after reconnection.
    package func replaceConnection() {
        perform(core.session.quitReplaceConnection())
    }

    /// Records ordered reader closure without confusing it with process death in bundle mode.
    @discardableResult
    package func transportDidDisconnect() -> CoreExitDisposition? {
        perform(core.session.quitTransportDidDisconnect()).disposition
    }

    /// Ends a bounded wait when a broken transport does not produce a confirmed quit.
    package func transportRecoveryDidExpire() {
        perform(core.session.quitTransportRecoveryDidExpire())
    }

    /// Releases AppKit without leaving a pending request on the BEAM.
    package func startupDidFail() {
        perform(core.session.quitStartupDidFail())
    }

    /// Performs one set of directives in the order the core gives them. A request that cannot be written is reported back, and the core's answer to that is performed too.
    @discardableResult
    private func perform(_ directives: MingaQuitDirectives) -> MingaQuitDirectives {
        if let requestID = directives.requestToSend {
            let delivered = sendRequest(requestID)
            let sent = core.session.quitRequestSent(delivered: delivered)
            perform(effectsOf: directives)
            perform(effectsOf: sent)
            var combined = directives
            combined.pending = sent.pending
            return combined
        }
        perform(effectsOf: directives)
        return directives
    }

    private func perform(effectsOf directives: MingaQuitDirectives) {
        // Every withdrawn attempt restores focus. The window must be back before a failure is shown on it.
        if directives.restoreFocus { cancelFarewell() }
        if let approved = directives.replyToHost {
            replyToAppKit(approved)
        } else if directives.quitApplication {
            quitApplication()
        }
        if let failure = directives.failure { presentFailure(failure) }
        if directives.restoreFocus { restoreFocus() }
    }
}
