import MingaCore
import MingaProtocol
import MingaUI
import AppKit
import Foundation
import Testing

// These tests share AppKit's main run loop and observe external process termination.
@Suite("Editor core lifecycle", .serialized)
@MainActor
struct EditorCoreLifecycleTests {
    @Test("a silent startup releases pending AppKit quit without closing the connection until the user acts")
    func silentStartupWithPendingQuit() {
        let fixture = Fixture(managed: false)
        fixture.lifecycle.waitForFirstFrame { fixture.events.startupTimeouts += 1 }
        #expect(fixture.quit.begin(waitingForFirstFrame: true) == .pending)
        runLifecycleModalLoop(until: { fixture.events.startupTimeouts == 1 })

        #expect(fixture.events.startupTimeouts == 1)
        #expect(fixture.events.quitRequests.isEmpty)
        #expect(fixture.events.replies == [false])
        #expect(fixture.events.retirements == 0)
        #expect(fixture.events.failures.isEmpty)
        fixture.lifecycle.abandonStartup()
        fixture.lifecycle.abandonStartup()
        #expect(fixture.events.retirements == 1)
    }

    @Test("a first frame leaves the normal quit handshake in charge, even if the startup alert was shown", arguments: [false, true])
    func startupFrameBeforeOrAfterDeadline(late: Bool) {
        let fixture = Fixture(managed: false)
        fixture.lifecycle.waitForFirstFrame { fixture.events.startupTimeouts += 1 }
        #expect(fixture.quit.begin(waitingForFirstFrame: true) == .pending)
        #expect(fixture.events.quitRequests.isEmpty)
        if late { runLifecycleModalLoop(until: { fixture.events.startupTimeouts == 1 }) }

        #expect(fixture.lifecycle.firstFrameDidCommit() == (late ? .recovered : .committed))
        waitPastDeadline()
        #expect(fixture.events.startupTimeouts == (late ? 1 : 0))
        fixture.lifecycle.abandonStartup()
        #expect(fixture.events.retirements == 0)
        if late {
            #expect(fixture.events.replies == [false])
            #expect(fixture.events.quitRequests.isEmpty)
            #expect(fixture.quit.begin() == .pending)
        }
        #expect(fixture.events.quitRequests == [1])
        fixture.lifecycle.receive(approval)
        fixture.lifecycle.readerDidClose()
        #expect(fixture.events.replies == (late ? [false, true] : [true]))
    }

    @Test("a broken startup transport reports its cause instead of the first-frame timeout")
    func startupTransportFailure() {
        let fixture = Fixture(managed: true)
        fixture.lifecycle.waitForFirstFrame { fixture.events.startupTimeouts += 1 }
        fixture.lifecycle.transportDidFail(message: "startup pipe broke")
        #expect(fixture.lifecycle.firstFrameDidCommit() == .ignored)
        runLifecycleModalLoop(until: { !fixture.events.failures.isEmpty })
        waitPastDeadline()

        #expect(fixture.events.failures == ["startup pipe broke"])
        #expect(fixture.events.startupTimeouts == 0)
        #expect(fixture.events.retirements == 1)
        #expect(fixture.manager?.exitIntent == .startupFailed)
    }

    @Test("a pipe failure does not invalidate the visible startup Quit action", arguments: [false, true])
    func quitWhileTimedOutTransportIsClosing(readerClosed: Bool) {
        let fixture = Fixture(managed: true)
        fixture.lifecycle.waitForFirstFrame { fixture.events.startupTimeouts += 1 }
        runLifecycleModalLoop(until: { fixture.events.startupTimeouts == 1 })

        if readerClosed {
            fixture.lifecycle.readerDidClose()
        } else {
            fixture.lifecycle.transportDidFail(message: "startup pipe broke")
        }
        fixture.lifecycle.abandonStartup()
        waitPastDeadline()

        #expect(fixture.events.retirements == 1)
        #expect(fixture.events.failures.isEmpty)
    }

    @Test("dev writer failure waits for ordered approval and EOF without recovery")
    func devWriterFailureBeforeEOF() {
        let fixture = Fixture(managed: false)
        #expect(fixture.quit.begin() == .pending)
        fixture.lifecycle.transportDidFail(message: "broken pipe")
        fixture.lifecycle.receive(approval)
        #expect(fixture.events.replies.isEmpty)
        fixture.lifecycle.readerDidClose()
        fixture.lifecycle.transportDidFail(message: "late writer failure")
        waitPastDeadline()

        #expect(fixture.events.replies == [true])
        #expect(fixture.events.retirements == 1)
        #expect(fixture.events.failures.isEmpty)
        #expect(fixture.events.terminations == 0)
    }

    @Test("dev core-initiated quit closes on EOF without a pending AppKit handshake")
    func devCoreInitiatedQuit() {
        let fixture = Fixture(managed: false)
        fixture.lifecycle.transportDidFail(message: "writer raced EOF")
        fixture.lifecycle.readerDidClose()
        waitPastDeadline()
        #expect(fixture.events.terminations == 1)
        #expect(fixture.events.replies.isEmpty)
        #expect(fixture.events.failures.isEmpty)
    }

    @Test("a bundled core that writes stray output before its first frame names it in the startup error")
    func unexpectedOutputBeforeFirstFrame() {
        let fixture = Fixture(managed: true)
        fixture.lifecycle.waitForFirstFrame { fixture.events.startupTimeouts += 1 }
        fixture.lifecycle.readerDidClose(.unexpectedOutput(preview: "Resolving Hex dependencies...\\n"))
        runLifecycleModalLoop(until: { !fixture.events.failures.isEmpty })

        #expect(fixture.events.failures == [
            "The editor core wrote unexpected output instead of a protocol frame, so the connection closed. The output began: \"Resolving Hex dependencies...\\n\""
        ])
        #expect(fixture.events.startupTimeouts == 0)
        #expect(fixture.manager?.exitIntent == .startupFailed)
    }

    @Test("a dev pipe that closes before the first frame offers native recovery")
    func devEOFBeforeFirstFrame() {
        let fixture = Fixture(managed: false)
        fixture.lifecycle.waitForFirstFrame { fixture.events.startupTimeouts += 1 }
        #expect(fixture.quit.begin(waitingForFirstFrame: true) == .pending)
        fixture.lifecycle.readerDidClose()
        waitPastDeadline()

        #expect(fixture.events.replies == [false])
        #expect(fixture.events.failures == ["The editor core connection closed before the first frame."])
        #expect(fixture.events.startupTimeouts == 0)
        #expect(fixture.events.terminations == 0)
    }

    @Test("bundle startup exit is reported rather than entering the automatic crash restart loop")
    func managedExitBeforeFirstFrame() throws {
        let fixture = Fixture(managed: true)
        let manager = try #require(fixture.manager)
        manager.onTermination = { fixture.lifecycle.coreDidExit(status: $0) }
        fixture.lifecycle.waitForFirstFrame { fixture.events.startupTimeouts += 1 }
        manager.handleTermination(status: 1, reason: .exit)
        waitPastDeadline()

        #expect(fixture.events.failures == ["The editor core exited before the first frame (status 1)."])
        #expect(fixture.events.startupTimeouts == 0)
        #expect(manager.exitIntent != .restartScheduled)
    }

    @Test("protocol evidence wins over writer, closure timer and fast exit",
          arguments: ["writer-timer", "fast-exit", "exit-before-reader"])
    func startupFailurePrecedence(order: String) {
        let fixture = Fixture(managed: true)
        fixture.lifecycle.waitForFirstFrame { Issue.record("Unexpected timeout") }
        if order == "writer-timer" { fixture.lifecycle.transportDidFail(message: "broken pipe") }
        if order == "exit-before-reader" { #expect(fixture.lifecycle.coreDidExit(status: 1)) }
        fixture.lifecycle.readerDidClose(.unexpectedOutput(preview: "boot diagnostic"))
        if order == "fast-exit" { #expect(fixture.lifecycle.coreDidExit(status: 0)) }
        runLifecycleModalLoop { !fixture.events.failures.isEmpty }
        #expect(fixture.events.failures.count == 1)
        #expect(fixture.events.failures.first?.contains("boot diagnostic") == true)
        #expect(fixture.events.retirements == 1)

        fixture.lifecycle.replaceConnection()
        fixture.lifecycle.waitForFirstFrame { Issue.record("Unexpected timeout") }
        #expect(fixture.lifecycle.firstFrameDidCommit() == .committed)
        waitPastDeadline()
        #expect(fixture.events.retirements == 1)
    }

    @Test("only a deliberate editor quit closes the app when final writes race exit",
          arguments: [false, true], [Int32(0), BEAMProcessManager.quitExitCode])
    func managedCoreExit(exitFirst: Bool, status: Int32) throws {
        let fixture = Fixture(managed: true)
        let manager = try #require(fixture.manager)
        manager.onTermination = { fixture.lifecycle.coreDidExit(status: $0) }
        manager.onNormalExit = { fixture.events.terminations += 1 }
        manager.onCrash = { fixture.events.coreStops += 1 }
        fixture.lifecycle.waitForFirstFrame { Issue.record("Unexpected timeout") }
        #expect(fixture.lifecycle.firstFrameDidCommit() == .committed)
        if exitFirst { manager.handleTermination(status: status, reason: .exit) }
        fixture.lifecycle.transportDidFail(message: "EPIPE")
        fixture.lifecycle.readerDidClose()
        if !exitFirst { manager.handleTermination(status: status, reason: .exit) }
        waitPastDeadline()

        let deliberate = status == BEAMProcessManager.quitExitCode
        #expect(fixture.events.terminations == (deliberate ? 1 : 0))
        #expect(fixture.events.failures.count + fixture.events.coreStops == (deliberate ? 0 : 1))
        #expect(fixture.events.retirements == 1)
        #expect(fixture.events.replies.isEmpty)
        #expect(manager.exitIntent != .restartScheduled)
    }

    @Test("unexpected nonzero exit remains eligible for automatic restart without a pending quit")
    func unexpectedCrashRetainsRestartPolicy() throws {
        let fixture = Fixture(managed: true)
        let manager = try #require(fixture.manager)
        manager.onTermination = { fixture.lifecycle.coreDidExit(status: $0) }
        defer { manager.beginAppShutdown() }
        manager.handleTermination(status: 1, reason: .exit)
        #expect(manager.exitIntent == .restartScheduled)
        #expect(fixture.events.retirements == 1)
        #expect(fixture.events.replies.isEmpty)
        #expect(fixture.events.failures.isEmpty)
    }

    @Test("dead core without final approval quits after the native-modal drain deadline")
    func missingFinalApprovalDeadline() throws {
        let fixture = Fixture(managed: true)
        let manager = try #require(fixture.manager)
        manager.onTermination = { fixture.lifecycle.coreDidExit(status: $0) }
        #expect(fixture.quit.begin() == .pending)
        manager.handleTermination(status: 1, reason: .exit)
        runLifecycleModalLoop(until: { !fixture.events.replies.isEmpty })
        #expect(fixture.events.replies == [true])
        #expect(fixture.events.retirements == 1)
        #expect(fixture.events.coreStops == 0)
        #expect(manager.exitIntent == .appShutdown)
    }

    @Test("dev core that dies while its quit prompt shows quits the app instead of stranding it", arguments: [false, true])
    func devCoreDiesWhilePromptShows(secondQuit: Bool) {
        let fixture = Fixture(managed: false)
        #expect(fixture.quit.begin() == .pending)
        fixture.lifecycle.receive(ApplicationQuitResponse(requestID: 1, outcome: .needsDecision, dirtyCount: 1, bufferName: "", detail: ""))
        #expect(fixture.events.replies == [false])
        if secondQuit {
            // A second Quit while the prompt shows is cancelled at once and leaves the pending quit as it was.
            #expect(fixture.quit.begin() == .rejected)
        }

        fixture.lifecycle.readerDidClose()
        waitPastDeadline()

        #expect(fixture.events.appQuits == 1)
        #expect(fixture.events.replies == [false])
        #expect(fixture.events.failures.isEmpty)
        #expect(fixture.events.coreStops == 0)
        #expect(fixture.events.retirements == 1)
        #expect(fixture.quit.state == .idle)
    }

    @Test("approved nonzero exit retires the connection and ignores late failures")
    func approvedNonzeroExitThenLateFailure() throws {
        let fixture = Fixture(managed: true)
        let manager = try #require(fixture.manager)
        manager.onTermination = { fixture.lifecycle.coreDidExit(status: $0) }
        #expect(fixture.quit.begin() == .pending)
        fixture.lifecycle.receive(approval)
        fixture.lifecycle.readerDidClose()
        manager.handleTermination(status: 1, reason: .exit)
        fixture.lifecycle.transportDidFail(message: "late writer")
        fixture.lifecycle.readerDidClose()
        waitPastDeadline()

        #expect(fixture.events.replies == [true])
        #expect(fixture.events.retirements == 1)
        #expect(fixture.events.failures.isEmpty)
        #expect(manager.exitIntent == .appShutdown)
    }

    @Test("process death before final approval keeps reader delivery alive and suppresses late writer failure")
    func exitBeforeApproval() throws {
        let fixture = Fixture(managed: true)
        let manager = try #require(fixture.manager)
        manager.onTermination = { fixture.lifecycle.coreDidExit(status: $0) }
        #expect(fixture.quit.begin() == .pending)
        manager.handleTermination(status: 1, reason: .exit)
        fixture.lifecycle.transportDidFail(message: "late writer")
        #expect(fixture.events.retirements == 0)
        #expect(manager.exitIntent != .restartScheduled)
        fixture.lifecycle.receive(approval)
        fixture.lifecycle.readerDidClose()
        waitPastDeadline()

        #expect(fixture.events.replies == [true])
        #expect(fixture.events.retirements == 1)
        #expect(fixture.events.failures.isEmpty)
        #expect(manager.exitIntent == .appShutdown)
    }

    @Test("live managed process reaches bounded recovery inside the native quit modal loop")
    func liveProcessDeadlineDuringNativeTermination() throws {
        let fixture = Fixture(managed: true)
        let manager = try #require(fixture.manager)
        manager.start(configuration: BEAMLaunchConfiguration(
            executableURL: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["10"],
            environment: [:],
            workingDirectoryURL: FileManager.default.temporaryDirectory
        ))
        defer { manager.abortStartup() }
        #expect(manager.hasLiveProcess)
        #expect(fixture.quit.begin() == .pending)
        fixture.lifecycle.receive(approval)
        fixture.lifecycle.transportDidFail(message: "broken live connection")
        runLifecycleModalLoop(until: { !fixture.events.failures.isEmpty })

        #expect(manager.hasLiveProcess)
        #expect(fixture.events.replies == [false])
        #expect(fixture.events.retirements == 1)
        #expect(fixture.events.failures == ["broken live connection"])
    }

    @Test("dev transport failure without EOF also reaches bounded recovery")
    func devTransportDeadline() {
        let fixture = Fixture(managed: false)
        fixture.lifecycle.transportDidFail(message: "broken parent connection")
        runLifecycleModalLoop(until: { !fixture.events.failures.isEmpty })
        #expect(fixture.events.failures == ["broken parent connection"])
        #expect(fixture.events.retirements == 1)
        #expect(fixture.events.terminations == 0)
    }

    @Test("reconnection invalidates the old deadline and accepts a later connection failure")
    func replacementInvalidatesDeadline() {
        let fixture = Fixture(managed: true)
        fixture.lifecycle.transportDidFail(message: "old connection")
        fixture.lifecycle.replaceConnection()
        waitPastDeadline()
        #expect(fixture.events.failures.isEmpty)
        #expect(fixture.events.retirements == 0)
        fixture.lifecycle.transportDidFail(message: "new connection")
        runLifecycleModalLoop(until: { !fixture.events.failures.isEmpty })
        #expect(fixture.events.failures == ["new connection"])
    }

    @Test("retiring a real socket after a committed frame cannot turn the child's clean EOF exit into Quit", arguments: [false, true])
    func cleanExitAfterRetirement(writerFirst: Bool) throws {
        let manager = BEAMProcessManager()
        defer { manager.abortStartup() }
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        let payload = CoreFrameHarness.payload(CoreFrameHarness.keyframe(frameSeq: 1))
        var length = UInt32(payload.count).bigEndian
        let frame = withUnsafeBytes(of: &length) { Data($0) } + payload
        let escaped = frame.map { String(format: "\\%03o", $0) }.joined()
        // The newline releases the bad header. Only retirement of the socket
        // releases the second read, just like a VM that exits zero on EOF.
        manager.start(configuration: BEAMLaunchConfiguration(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf '\(escaped)' >&0; read -r x; printf 'oops' >&0; read -r x; exit 0"],
            environment: [:], workingDirectoryURL: FileManager.default.temporaryDirectory
        ))
        let output = try #require(manager.writeHandle)
        var connection: ProtocolConnection?
        var events: [String] = []
        let quit = ApplicationQuitCoordinator(
            core: harness.core, sendRequest: { _ in false },
            replyToAppKit: { _ in Issue.record("No quit in flight") },
            presentFailure: { _ in }, restoreFocus: {}
        )
        let lifecycle = EditorCoreLifecycle(
            quitCoordinator: quit, processManager: manager, closureTimeout: 0.25,
            retireConnection: {
                #expect(manager.exitIntent == .transportFailed)
                dispatcher.retireConnection()
                connection?.stop()
            },
            presentTransportFailure: { _ in events.append("choice") },
            presentCoreStopped: { events.append("stopped") },
            terminateApplication: { events.append("quit") }
        )
        manager.onTermination = { status in
            events.append("exit \(status)")
            return lifecycle.coreDidExit(status: status)
        }
        manager.onNormalExit = { events.append("quit") }
        lifecycle.waitForFirstFrame { Issue.record("Startup timed out") }
        dispatcher.replaceConnection(with: 1)
        dispatcher.onFirstRender = {
            #expect(lifecycle.firstFrameDidCommit() == .committed)
            events.append("frame")
        }
        let fail: @MainActor @Sendable (OutboundTransportFailureReport) -> Void = { report in
            events.append("writer")
            lifecycle.transportDidFail(message: report.userFacingMessage)
        }
        connection = try ProtocolConnection(
            connectionID: 1, readHandle: try #require(manager.readHandle), writeHandle: output,
            isCurrent: { $0 == 1 }, consume: { dispatcher.dispatch($0, connectionID: $1) },
            onTransportFailure: fail, onInputRejection: { _ in },
            onReaderDisconnect: { _, _, reason in
                events.append("reader")
                lifecycle.readerDidClose(reason)
            },
            encoderFactory: { try ProtocolWriter(output: $0, maxBufferSize: 4, onTransportFailure: fail) }
        )
        manager.transferPipeOwnership()
        let owned = try #require(connection)
        defer { owned.stop(); connection = nil }
        owned.start()
        runLifecycleModalLoop { events.contains("frame") }
        try #require(events == ["frame"])
        if writerFirst {
            #expect(!owned.encoder.send(.executeCommand(name: "edit")).wasAccepted)
            runLifecycleModalLoop { events.contains("writer") }
        }
        try output.write(contentsOf: Data([10]))
        runLifecycleModalLoop { events.contains("reader") }
        if !writerFirst {
            #expect(!owned.encoder.send(.executeCommand(name: "edit")).wasAccepted)
        }
        runLifecycleModalLoop { manager.process == nil }
        let failures = writerFirst ? ["writer", "reader"] : ["reader", "writer"]
        #expect(events == ["frame"] + failures + ["choice", "exit 0"])
        #expect(!lifecycle.acceptsResetProbe)
        #expect(lifecycle.firstFrameDidCommit() == .ignored)
    }

    @Test("reset probes and old frames do not finish a replacement or revive retirement")
    func replacementRequiresCurrentCommit() {
        let fixture = Fixture(managed: true)
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var commits: [UInt64] = []
        var probes: [UInt32] = []
        for id in UInt64(1)...3 {
            dispatcher.replaceConnection(with: id)
            fixture.lifecycle.replaceConnection()
            fixture.lifecycle.waitForFirstFrame(isReplacement: id > 1) { Issue.record("Unexpected cold timeout") }
            dispatcher.onFirstRender = {
                if fixture.lifecycle.firstFrameDidCommit() == .committed { commits.append(id) }
            }
            dispatcher.onResetProbe = { epoch in
                if fixture.lifecycle.acceptsResetProbe { probes.append(epoch) }
            }
            if id == 1 {
                harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, connectionID: id)
                harness.send([.resetProbe(epoch: 11)], to: dispatcher, connectionID: id)
                fixture.lifecycle.transportDidFail(message: "retiring")
                harness.send([.resetProbe(epoch: 12)], to: dispatcher, connectionID: id)
            } else {
                harness.send([.resetProbe(epoch: 13)], to: dispatcher, connectionID: id - 1)
                harness.send(CoreFrameHarness.keyframe(frameSeq: 2), to: dispatcher, connectionID: id - 1)
                harness.send([.resetProbe(epoch: UInt32(id))], to: dispatcher, connectionID: id)
                #expect(commits.last == id - 1)
                if id == 2 {
                    harness.send(CoreFrameHarness.keyframe(frameSeq: 1), to: dispatcher, connectionID: id)
                }
            }
        }
        runLifecycleModalLoop { !fixture.events.failures.isEmpty }
        #expect(commits == [1, 2])
        #expect(probes == [11, 2, 3])
        #expect(fixture.events.failures == ["The replacement editor core did not send its first frame in time."])
        #expect(!fixture.lifecycle.acceptsResetProbe)
        #expect(fixture.lifecycle.firstFrameDidCommit() == .ignored)
    }

    @Test("pending, canceled, deciding or approved quit uses Rust's disposition in either order",
          arguments: [false, true], [ApplicationQuitResponse.Outcome.cancelled, .saveFailed, .needsDecision, .proceeding])
    func quitRacingFailure(exitFirst: Bool, outcome: ApplicationQuitResponse.Outcome) throws {
        let fixture = Fixture(managed: true)
        let manager = try #require(fixture.manager)
        manager.onTermination = { fixture.lifecycle.coreDidExit(status: $0) }
        manager.onNormalExit = { fixture.events.terminations += 1 }
        #expect(fixture.quit.begin() == .pending)
        fixture.lifecycle.transportDidFail(message: "socket broke")
        if exitFirst { manager.handleTermination(status: 0, reason: .exit) }
        fixture.lifecycle.receive(ApplicationQuitResponse(
            requestID: 1, outcome: outcome, dirtyCount: 1, bufferName: "dirty", detail: "failure"
        ))
        fixture.lifecycle.readerDidClose()
        if !exitFirst { manager.handleTermination(status: 0, reason: .exit) }
        #expect(fixture.events.terminations == 0)
        #expect(fixture.events.retirements == 1)
        if outcome == .cancelled || outcome == .saveFailed {
            #expect(fixture.events.replies == [false])
            #expect(fixture.events.failures.count + fixture.events.coreStops == 1)
            #expect(!manager.isShuttingDown)
        } else {
            #expect(fixture.events.replies.last == true || fixture.events.appQuits == 1)
            #expect(manager.isShuttingDown)
            #expect(fixture.events.coreStops == 0)
            #expect(fixture.events.failures.isEmpty)
        }
    }

    private var approval: ApplicationQuitResponse {
        ApplicationQuitResponse(requestID: 1, outcome: .proceeding, dirtyCount: 0, bufferName: "", detail: "")
    }

    private func waitPastDeadline() {
        let completion = Observations()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.04) {
            MainRunLoopAction { completion.terminations = 1 }.enqueue()
        }
        runLifecycleModalLoop(until: { completion.terminations == 1 })
    }

    @MainActor
    private final class Observations {
        var replies: [Bool] = []
        var failures: [String] = []
        var retirements = 0
        var terminations = 0
        var coreStops = 0
        var appQuits = 0
        var startupTimeouts = 0
        var quitRequests: [UInt32] = []
    }

    @MainActor
    private struct Fixture {
        let events: Observations
        let quit: ApplicationQuitCoordinator
        let manager: BEAMProcessManager?
        let lifecycle: EditorCoreLifecycle

        init(managed: Bool) {
            let events = Observations()
            let quit = ApplicationQuitCoordinator(core: EditorCoreSession(),
                sendRequest: { requestID in
                    events.quitRequests.append(requestID)
                    return true
                },
                replyToAppKit: { events.replies.append($0) },
                quitApplication: { events.appQuits += 1 },
                presentFailure: { _ in },
                restoreFocus: {}
            )
            let manager = managed ? BEAMProcessManager() : nil
            self.events = events
            self.quit = quit
            self.manager = manager
            self.lifecycle = EditorCoreLifecycle(
                quitCoordinator: quit,
                processManager: manager,
                closureTimeout: 0.01,
                startupTimeout: 0.01,
                retireConnection: { events.retirements += 1 },
                presentTransportFailure: { events.failures.append($0) },
                presentCoreStopped: { events.coreStops += 1 },
                terminateApplication: { events.terminations += 1 }
            )
        }
    }
}

@MainActor
private func runLifecycleModalLoop(until completed: () -> Bool) {
    let deadline = Date(timeIntervalSinceNow: 2)
    while !completed(), Date() < deadline {
        RunLoop.main.run(mode: .modalPanel, before: deadline)
    }
}
