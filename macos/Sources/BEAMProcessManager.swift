/// Manages the BEAM child process when running in bundle mode.
///
/// When the user launches Minga.app from Finder, Spotlight, or the Dock,
/// this class discovers the embedded BEAM release inside the app bundle,
/// spawns it as a child process, and monitors its lifecycle.
///
/// The BEAM receives `MINGA_PORT_MODE=connected` in its environment,
/// which tells Port.Manager to open `{:fd, 0, 0}` instead of spawning
/// a GUI process. The BEAM's stdin is one end of a socketpair that carries
/// the protocol in both directions; our end feeds ProtocolReader and
/// ProtocolWriter. The BEAM's stdout and stderr are ordinary pipes that
/// `CoreOutputRelay` drains into the log, so nothing the core prints
/// (Mix, Hex, an extension, the VM itself) can be read as a frame.
///
/// Crash recovery: if the BEAM exits unexpectedly, the manager attempts
/// automatic restart with exponential backoff (max 3 restarts in 5 seconds).
/// After the limit is exceeded, the onCrash callback fires so the app
/// can show an error UI.

import Foundation
import Darwin
import MingaUI
import os

private let beamLog = Logger(subsystem: PortLogger.subsystem, category: "BEAMProcess")

@MainActor
package final class BEAMProcessManager {
    /// Stable identity retained across BEAM child restarts in this app process.
    private let appInstanceID = UUID().uuidString.lowercased()

    /// Optional nonce supplied only by the launcher that created this app instance.
    private let launchNonce = BEAMLaunchConfiguration.launchNonce(
        from: ProcessInfo.processInfo.arguments
    )
    /// File handle for reading protocol messages from the BEAM (our end of the protocol socket).
    package private(set) var readHandle: FileHandle?

    /// File handle for writing protocol messages to the BEAM (a duplicate descriptor of our end of the protocol socket).
    package private(set) var writeHandle: FileHandle?

    /// The running BEAM child process. Its identity decides whether a termination callback is current.
    package private(set) var process: Process?
    private var pendingReplacement: Replacement?
    package private(set) var isSafeMode = false
    package private(set) var startupOutput: StartupOutput?

    package func firstFrameCommitted() {
        startupOutput = nil
    }

    /// Elapsed time on the injected clock, used for child stop deadlines.
    private let elapsed: @Sendable () -> Duration

    /// Suspends for a delay on the injected clock. Throws when the waiting task is cancelled.
    private let sleep: @Sendable (Duration) async throws -> Void

    private struct Replacement {
        /// Elapsed time on the injected clock after which the stopping core has timed out.
        let deadline: Duration
        let inSafeMode: Bool
        let onFailure: (StartupFailure) -> Void
    }

    /// Called when the BEAM exits unexpectedly and restart limits are exceeded.
    package var onCrash: (@MainActor () -> Void)?

    /// Lets application termination claim a process exit before automatic restart policy runs.
    package var onTermination: (@MainActor (_ status: Int32) -> Bool)?

    /// Exit code returned by the BEAM when the user explicitly requests a fresh-process restart (`SPC q r` / `:restart`).
    package nonisolated static let restartExitCode: Int32 = 75

    /// BufferManagement reserves this status for deliberate quit. Socket EOF
    /// stops the same child with status zero, independently of user intent.
    package nonisolated static let quitExitCode: Int32 = 76

    /// Called when the editor explicitly quit, without a pending native handshake.
    package var onNormalExit: (@MainActor () -> Void)?

    /// Called when the BEAM exits with `restartExitCode` to request an intentional fresh BEAM process.
    package var onIntentionalRestart: (@MainActor () -> Void)?

    /// Called each time the BEAM process starts (initial or restart).
    /// Provides the new read/write handles for protocol communication.
    package var onBEAMReady: (@MainActor (_ readHandle: FileHandle, _ writeHandle: FileHandle) -> Void)?

    /// Updates or clears the compilation status of the current owned startup.
    package var onStartupCompile: (@MainActor (String?) -> Void)?

    // Restart backoff tracking (OTP-style: max restarts in a time window).
    private var restartTimestamps: [Date] = []
    private let maxRestarts = 3
    private let windowSeconds: TimeInterval = 5.0

    package enum ExitIntent: Equatable, Sendable {
        case running
        case transportFailed
        case restartScheduled
        case startupFailed
        case appShutdown
    }

    package private(set) var exitIntent: ExitIntent = .running
    package var isShuttingDown: Bool { exitIntent == .appShutdown }

    /// Cancellable watchdog that fires when a stopping process does not exit within the retry timeout.
    private var shutdownWatchdogTask: Task<Void, Never>?

    /// The current stop watchdog, so tests can wait for a woken watchdog to finish.
    package var shutdownWatchdogTaskForTesting: Task<Void, Never>? { shutdownWatchdogTask }

    /// Cancellable delayed restart scheduled after a crash within the restart budget.
    private var restartDelayTask: Task<Void, Never>?

    /// URLs for files passed via Finder "Open With" before the BEAM is ready.
    /// Flushed to the BEAM once the protocol signals ready.
    private(set) var pendingFileURLs: [URL] = []

    /// App Nap / termination assertion held for the lifetime of the BEAM child.
    ///
    /// Without this, macOS can App Nap (suspend) or automatically terminate the
    /// GUI process once it is fully occluded or hidden. A suspended GUI stops
    /// draining the protocol socket (render backpressure) and, if the process
    /// is reaped, drops its end of the socket. A dropped socket reaches the
    /// BEAM as EOF, which Frontend.Manager treats as "GUI exited" and answers
    /// with `System.stop(0)` — tearing down the whole editor node, buffers and
    /// undo included (#2698). Holding a `userInitiated` activity keeps the GUI
    /// scheduled and un-reaped while the editor core is alive; system sleep is
    /// still allowed (handled separately via the sleep/wake notifications).
    private var backgroundActivity: (any NSObjectProtocol)?

    /// Whether a BEAM child is currently running.
    package var hasLiveProcess: Bool { process?.isRunning ?? false }

    /// Creates a manager whose stop deadlines, watchdog, and restart delays use `clock`.
    /// Production uses the continuous clock; tests inject a manually advanced clock.
    package init<C: Clock<Duration>>(clock: C = ContinuousClock()) {
        let origin = clock.now
        elapsed = { origin.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
    }

    /// Whether the app is responsible for launching its editor core.
    package static var isBundleMode: Bool {
        Bundle.main.object(forInfoDictionaryKey: "MingaEmbeddedCore") as? Bool == true
            || BEAMLaunchInputAcquirer.embeddedExecutableURL() != nil
    }

    package enum StartupFailure: Equatable {
        case missingRelease
        case missingDevelopmentProfile
        case launch(String)
        case previousCoreStopTimedOut
    }

    /// Acquires current bundle inputs and spawns the owned BEAM child.
    package func start(onStartupFailure: ((StartupFailure) -> Void)? = nil) {
        guard exitIntent != .appShutdown, process == nil else { return }
        let environment = ProcessInfo.processInfo.environment
        guard let configuration = launchConfiguration(environment: environment) else {
            PortLogger.report(.error, "No embedded BEAM release found", to: beamLog)
            onStartupFailure?(.missingRelease)
            return
        }
        guard EmbeddedCoreProfile.permitsLaunch(environment) else {
            PortLogger.report(.error, "Debug embedded core requires a private development profile", to: beamLog)
            onStartupFailure?(.missingDevelopmentProfile)
            return
        }
        start(configuration: configuration, onStartupFailure: onStartupFailure)
    }

    /// Spawns a child from complete launch inputs and observes its termination.
    package func start(configuration: BEAMLaunchConfiguration, onStartupFailure: ((StartupFailure) -> Void)? = nil) {
        guard exitIntent != .appShutdown, process == nil else { return }
        cancelPendingTasks()
        exitIntent = .running
        let safeMode = configuration.environment["MINGA_SAFE_MODE"]
        isSafeMode = safeMode == "1" || safeMode == "true"

        // Prevent App Nap / automatic + sudden termination while the BEAM lives.
        beginBackgroundActivityIfNeeded()

        let proc = Process()
        proc.executableURL = configuration.executableURL
        proc.arguments = configuration.arguments
        proc.environment = configuration.environment
        proc.currentDirectoryURL = configuration.workingDirectoryURL

        // The protocol runs on one socket that is the core's stdin, so its stdout can stay an ordinary output.
        let socket: ProtocolSocketPair
        do {
            socket = try ProtocolSocketPair.make()
        } catch {
            PortLogger.report(.error, "Failed to create the editor core protocol socket", to: beamLog, privateDetail: error.localizedDescription)
            endBackgroundActivity()
            if let onStartupFailure {
                onStartupFailure(.launch(error.localizedDescription))
            } else {
                onCrash?()
            }
            return
        }
        let stdoutPipe = Pipe()
        proc.standardInput = socket.coreEnd
        proc.standardOutput = stdoutPipe

        let stderrPipe = configuration.environment["MINGA_BOOT_PROGRESS"] == "native" ? Pipe() : nil
        if let stderrPipe {
            proc.standardError = stderrPipe
        } else {
            proc.standardError = FileHandle.standardError
        }

        proc.terminationHandler = { [weak self] process in
            MainRunLoopAction {
                self?.processDidTerminate(process)
            }.enqueue()
        }

        do {
            try proc.run()
        } catch {
            PortLogger.report(.error, "Failed to start BEAM", to: beamLog, privateDetail: error.localizedDescription)
            for handle in [socket.coreEnd, socket.readHandle, socket.writeHandle,
                           stdoutPipe.fileHandleForReading, stdoutPipe.fileHandleForWriting] {
                closeLaunchHandle(handle)
            }
            if let stderrPipe {
                closeLaunchHandle(stderrPipe.fileHandleForReading)
                closeLaunchHandle(stderrPipe.fileHandleForWriting)
            }
            endBackgroundActivity()
            if let onStartupFailure {
                onStartupFailure(.launch(error.localizedDescription))
            } else {
                onCrash?()
            }
            return
        }

        // Process closes the child's pipe ends in this process, but not a plain file handle. The child holds its own copy of the core end now; ours must close, or the BEAM never sees EOF when we retire our end.
        closeLaunchHandle(socket.coreEnd)

        self.process = proc
        self.readHandle = socket.readHandle
        self.writeHandle = socket.writeHandle

        let logURL = CoreOutputLog.url(environment: configuration.environment)
        let output = StartupOutput(environment: configuration.environment)
        startupOutput = output
        CoreOutputRelay.relay(stdoutPipe.fileHandleForReading, stream: .stdout, logURL: logURL, startup: output)
        if let stderrPipe {
            CoreOutputRelay.relay(stderrPipe.fileHandleForReading, stream: .stderr, logURL: logURL, startup: output) { [weak self, weak proc] name in
                MainRunLoopAction {
                    guard let self, let proc, self.process === proc, self.exitIntent == .running else { return }
                    self.onStartupCompile?(name)
                }.enqueue()
            }
        }

        PortLogger.report(.info, "BEAM started (pid \(proc.processIdentifier))", to: beamLog)

        onBEAMReady?(socket.readHandle, socket.writeHandle)
    }

    /// Buffers a file URL for opening once the BEAM is ready.
    func bufferFileURL(_ url: URL) {
        pendingFileURLs.append(url)
    }

    /// Returns and clears the pending file URLs.
    func flushPendingFileURLs() -> [URL] {
        let urls = pendingFileURLs
        pendingFileURLs = []
        return urls
    }

    /// Sends SIGUSR2 to the BEAM so the Watchdog restarts the editor core while preserving buffers.
    package func sendRecoveryRestartSignal() {
        guard let proc = process, proc.isRunning else { return }
        kill(proc.processIdentifier, SIGUSR2)
    }

    /// A socket shutdown can cause an otherwise healthy VM to exit zero. Record
    /// why we closed it before releasing either descriptor.
    package func retireFailedTransport() {
        guard exitIntent == .running else { return }
        exitIntent = .transportFailed
    }

    /// Both recovery choices require an explicit new attempt and the old child's exit.
    package func restartAfterRecovery(
        stopTimeout: TimeInterval = 3,
        onFailure: @escaping (StartupFailure) -> Void
    ) {
        guard exitIntent != .restartScheduled else { return }
        retireFailedTransport()
        replaceCore(inSafeMode: false, stopTimeout: stopTimeout, onFailure: onFailure)
    }

    /// Keeps a failed startup's child owned without allowing its exit to launch another core automatically.
    func suppressStartupRestart() {
        guard exitIntent != .appShutdown else { return }
        exitIntent = .startupFailed
    }

    /// Stops a child that never received a protocol connection, while preserving explicit Retry.
    package func stopUnconnectedStartup() {
        suppressStartupRestart()
        closeLaunchPipes()
        if let process, process.isRunning { process.terminate() }
    }

    /// Replaces the startup core only after its termination callback. A slow stop never starts a second child.
    package func retryStartup(
        inSafeMode: Bool = false,
        stopTimeout: TimeInterval = 3,
        onFailure: @escaping (StartupFailure) -> Void
    ) {
        startupOutput = nil
        suppressStartupRestart()
        replaceCore(inSafeMode: inSafeMode, stopTimeout: stopTimeout, onFailure: onFailure)
    }

    private func replaceCore(
        inSafeMode: Bool, stopTimeout: TimeInterval, onFailure: @escaping (StartupFailure) -> Void
    ) {
        guard exitIntent != .appShutdown, pendingReplacement == nil else { return }
        restartTimestamps.removeAll()
        guard let stopping = process else {
            startReplacement(inSafeMode: inSafeMode, onFailure: onFailure)
            return
        }

        let deadline = elapsed() + .seconds(stopTimeout)
        pendingReplacement = Replacement(deadline: deadline, inSafeMode: inSafeMode, onFailure: onFailure)
        if stopping.isRunning { stopping.terminate() }
        shutdownWatchdogTask = Task { [weak self, sleep, elapsed] in
            do {
                try await sleep(deadline - elapsed())
            } catch {
                return
            }
            // A canceled watchdog may already be runnable. Even another
            // attempt to stop the very same Process must not inherit it.
            guard !Task.isCancelled, let self, self.process === stopping,
                  let retry = self.pendingReplacement else { return }
            self.shutdownWatchdogTask = nil
            self.pendingReplacement = nil
            retry.onFailure(.previousCoreStopTimedOut)
        }
    }

    private func startReplacement(inSafeMode: Bool, onFailure: @escaping (StartupFailure) -> Void) {
        isSafeMode = isSafeMode || inSafeMode
        start(onStartupFailure: onFailure)
    }

    package func beginAppShutdown() {
        exitIntent = .appShutdown
        pendingReplacement = nil
        cancelPendingTasks()
    }

    /// Hands the launch pipes to a successfully constructed ProtocolConnection without closing them.
    package func transferPipeOwnership() {
        readHandle = nil
        writeHandle = nil
    }

    /// Aborts an owned launch without blocking the main actor or scheduling a restart.
    package func abortStartup() {
        beginAppShutdown()
        if let process, process.isRunning {
            process.terminate()
        }
        closeLaunchPipes()
        if process == nil {
            endBackgroundActivity()
        }
    }

    private func closeLaunchPipes() {
        let handles = [writeHandle, readHandle].compactMap { $0 }
        writeHandle = nil
        readHandle = nil
        for handle in handles {
            closeLaunchHandle(handle)
        }
    }

    private func closeLaunchHandle(_ handle: FileHandle) {
        do {
            try handle.close()
        } catch {
            PortLogger.report(.warning, "Failed to close BEAM launch handle", to: beamLog, privateDetail: error.localizedDescription)
        }
    }

    // MARK: - Termination decision (pure, testable)

    /// What to do when the BEAM child process exits.
    package enum TerminationOutcome: Equatable {
        /// Releasing an already retired child never authorizes termination or relaunch.
        case retired
        /// Deliberate editor quit: let the app close.
        case normalExit
        /// Explicit editor restart request (`SPC q r` / `:restart`): respawn immediately without spending crash budget.
        case intentionalRestart
        /// Unexpected crash within the restart budget: respawn after `delay`.
        case restart(delay: TimeInterval)
        /// Unrequested clean exit or exhausted crash budget: let the user decide.
        case giveUp
    }

    /// Decides the termination outcome from inputs only. Pure and synchronous:
    /// it performs no I/O and never blocks, so the main actor stays free when
    /// the termination handler calls it (#2698 defect B).
    package nonisolated static func terminationOutcome(
        status: Int32,
        exitIntent: ExitIntent,
        recentRestartCount: Int,
        maxRestarts: Int
    ) -> TerminationOutcome {
        guard exitIntent == .running else { return .retired }
        if status == restartExitCode { return .intentionalRestart }
        if status == quitExitCode { return .normalExit }
        if status == 0 { return .giveUp }
        if recentRestartCount >= maxRestarts { return .giveUp }

        let attempt = recentRestartCount + 1
        // Exponential backoff: 100ms, 200ms, 400ms
        let delay = 0.1 * pow(2.0, Double(attempt - 1))
        return .restart(delay: delay)
    }

    // MARK: - Private

    private func cancelPendingTasks() {
        shutdownWatchdogTask?.cancel()
        shutdownWatchdogTask = nil
        restartDelayTask?.cancel()
        restartDelayTask = nil
    }

    /// Acquires current inputs for one start or restart, then applies launch policy in one pure build.
    private func launchConfiguration(environment: [String: String]) -> BEAMLaunchConfiguration? {
        guard let inputs = BEAMLaunchInputAcquirer.current(
            appInstanceID: appInstanceID,
            launchNonce: launchNonce,
            environment: environment
        ) else { return nil }

        return BEAMLaunchConfiguration.build(from: inputs, forceSafeMode: isSafeMode)
    }

    /// Applies a termination callback only when it belongs to the current child.
    /// A callback from a replaced or already handled process is stale and changes nothing.
    package func processDidTerminate(_ terminated: Process) {
        guard process === terminated else { return }
        handleTermination(status: terminated.terminationStatus, reason: terminated.terminationReason)
    }

    /// Handles BEAM exit. Kept non-`private` so the termination path can be
    /// exercised directly in tests that assert the main actor is not blocked.
    package func handleTermination(status: Int32, reason: Process.TerminationReason) {
        cancelPendingTasks()
        self.process = nil
        closeLaunchPipes()
        endBackgroundActivity()

        let message = "BEAM exited (status \(status), reason \(reason.rawValue))"
        let level: PortLogger.Level = status == 0 || status == Self.quitExitCode ? .info : .warning

        if let retry = pendingReplacement {
            PortLogger.report(level, message, to: beamLog)
            pendingReplacement = nil
            if elapsed() < retry.deadline {
                startReplacement(inSafeMode: retry.inSafeMode, onFailure: retry.onFailure)
            } else {
                retry.onFailure(.previousCoreStopTimedOut)
            }
            return
        }

        let terminationHandled = onTermination?(status) == true
        PortLogger.report(level, message, to: beamLog)
        if terminationHandled { return }

        // Prune old timestamps outside the restart window.
        let now = Date()
        let cutoff = now.addingTimeInterval(-windowSeconds)
        restartTimestamps.removeAll { $0 < cutoff }

        let outcome = Self.terminationOutcome(
            status: status,
            exitIntent: exitIntent,
            recentRestartCount: restartTimestamps.count,
            maxRestarts: maxRestarts
        )
        switch outcome {
        case .retired:
            break
        case .normalExit:
            onNormalExit?()

        case .intentionalRestart:
            restartTimestamps.removeAll()
            exitIntent = .restartScheduled
            PortLogger.report(.info, "Restarting BEAM at editor request", to: beamLog)
            onIntentionalRestart?()
            launchScheduledReplacement()

        case .giveUp:
            exitIntent = .running
            let reason = status == 0 ? "BEAM exited without an editor quit" : "Too many BEAM crashes (\(maxRestarts) in \(windowSeconds)s), giving up"
            PortLogger.report(.error, reason, to: beamLog)
            // Recovery is presented by onCrash; it must not block the main actor.
            onCrash?()

        case let .restart(delay):
            restartTimestamps.append(now)
            exitIntent = .restartScheduled
            PortLogger.report(.warning, "Restarting BEAM in \(delay)s", to: beamLog)
            restartDelayTask?.cancel()
            restartDelayTask = Task { [weak self, sleep] in
                do {
                    try await sleep(.seconds(delay))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.launchScheduledReplacement()
            }
        }
    }

    private func launchScheduledReplacement() {
        guard exitIntent == .restartScheduled else { return }
        start { [weak self] _ in
            self?.exitIntent = .transportFailed
            self?.onCrash?()
        }
    }

    // MARK: - App Nap / termination assertion

    private func beginBackgroundActivityIfNeeded() {
        guard backgroundActivity == nil else { return }
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "Minga editor core (BEAM) is running"
        )
    }

    private func endBackgroundActivity() {
        if let token = backgroundActivity {
            ProcessInfo.processInfo.endActivity(token)
            backgroundActivity = nil
        }
    }

    // MARK: - Test hooks

    /// Seeds the crash-backoff history so tests can drive the give-up path
    /// without spawning real processes.
    package func primeRestartHistoryForTesting(count: Int) {
        let now = Date()
        restartTimestamps = Array(repeating: now, count: count)
    }
}

/// Bounded line decoder for compile status records mixed with the core's ordinary stderr.
package struct StartupCompileRecords {
    static let prefix = Data("MINGA_STARTUP_COMPILE\t".utf8)
    private var line = Data()
    private var skipLine = false

    package init() {}

    private struct Record: Decodable {
        let name: String?
    }

    package mutating func consume(_ data: Data, deliver: (String?) -> Void) {
        for byte in data {
            if byte == 10 {
                if !skipLine, line.starts(with: Self.prefix),
                   let record = try? JSONDecoder().decode(Record.self, from: line.dropFirst(Self.prefix.count)) {
                    deliver(record.name)
                }
                line.removeAll(keepingCapacity: true)
                skipLine = false
            } else if !skipLine {
                if line.count == 1024 {
                    skipLine = true
                } else {
                    line.append(byte)
                }
            }
        }
    }
}

/// The connected-mode protocol transport: one socket that is the core's stdin and carries frames both ways.
///
/// The core opens it as `{:fd, 0, 0}`, so the core's stdout is never part of the protocol. The app reads and writes its own end through two descriptors, so the reader and encoder each own and close a handle as they did with two pipes; the socket closes, and the core sees EOF, once both are closed.
package struct ProtocolSocketPair {
    /// Passed to the core as its stdin. Close it in this process once the core has launched.
    package let coreEnd: FileHandle
    /// The app's end, read by `ProtocolReader`.
    package let readHandle: FileHandle
    /// A duplicate descriptor of the app's end, written by `ProtocolWriter`.
    package let writeHandle: FileHandle

    /// Large enough that a multi-megabyte frame streams without a wakeup for every few kilobytes; the 8 KiB default is several times slower than a pipe.
    private static let bufferBytes: Int32 = 1 << 20

    package static func make() throws -> ProtocolSocketPair {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw posixError() }
        let appEnd = descriptors[0]
        let coreEnd = descriptors[1]
        let writeEnd = fcntl(appEnd, F_DUPFD_CLOEXEC, 0)
        guard writeEnd >= 0 else {
            let error = posixError()
            close(appEnd)
            close(coreEnd)
            throw error
        }
        do {
            // Neither end may leak into another child; spawning the core installs its end as fd 0, which clears the flag there.
            for descriptor in [appEnd, coreEnd] where fcntl(descriptor, F_SETFD, FD_CLOEXEC) != 0 {
                throw posixError()
            }
            for descriptor in [appEnd, coreEnd] {
                try setOption(descriptor, SO_SNDBUF, bufferBytes)
                try setOption(descriptor, SO_RCVBUF, bufferBytes)
            }
            // A write after the core exits must fail with EPIPE, not signal the app.
            try setOption(appEnd, SO_NOSIGPIPE, 1)
        } catch {
            close(appEnd)
            close(coreEnd)
            close(writeEnd)
            throw error
        }
        return ProtocolSocketPair(
            coreEnd: FileHandle(fileDescriptor: coreEnd, closeOnDealloc: true),
            readHandle: FileHandle(fileDescriptor: appEnd, closeOnDealloc: true),
            writeHandle: FileHandle(fileDescriptor: writeEnd, closeOnDealloc: true)
        )
    }

    private static func setOption(_ descriptor: Int32, _ option: Int32, _ value: Int32) throws {
        var value = value
        guard setsockopt(descriptor, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw posixError()
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// Splits one of the core's output streams into bounded lines for the log.
package struct CoreOutputLines {
    /// Longer lines are cut here, so one runaway line cannot grow the buffer or the log without bound.
    package static let maxLineBytes = 1024
    private var line = Data()
    private var truncated = false
    // Only a startup line longer than the persistent sink's limit needs
    // extra storage. Never retain the capture through a blocking read.
    private weak var startup: StartupOutput?
    private var redaction = StartupReport.Redaction()
    private var overflow = Data()
    private var lostPrefix = false

    package init() {}

    init(startup: StartupOutput) {
        self.startup = startup
    }

    package mutating func consume(_ data: Data, deliver: (String) -> Void) {
        for byte in data {
            if byte == 10 {
                flush(deliver)
            } else if line.count < Self.maxLineBytes {
                line.append(byte)
            } else {
                if !truncated {
                    truncated = true
                    if startup != nil { overflow = line }
                }
                if !overflow.isEmpty {
                    if overflow.count == StartupOutput.byteLimit {
                        overflow = Data(overflow.suffix(StartupOutput.byteLimit / 2))
                        lostPrefix = true
                    }
                    overflow.append(byte)
                }
            }
        }
    }

    /// Delivers a final line that has no newline, at end of stream.
    package mutating func finish(deliver: (String) -> Void) {
        if !line.isEmpty || truncated { flush(deliver) }
    }

    private mutating func flush(_ deliver: (String) -> Void) {
        var text = String(decoding: line, as: UTF8.self)
        if text.hasSuffix("\r") { text.removeLast() }
        if truncated { text += "…" }
        if !text.isEmpty, !line.starts(with: StartupCompileRecords.prefix) {
            if let startup {
                if overflow.isEmpty {
                    startup.append(text, redaction: &redaction)
                } else {
                    if overflow.last == 13 { overflow.removeLast() }
                    startup.append(String(decoding: overflow, as: UTF8.self), redaction: &redaction, incomplete: lostPrefix)
                }
            }
            deliver(text)
        }
        line.removeAll(keepingCapacity: true)
        truncated = false
        overflow = Data()
        lostPrefix = false
    }
}

/// Drains the core's stdout or stderr off the main actor into the log.
///
/// Both streams carry text, never protocol frames: Mix, Hex, extensions and the VM print there at any time. Raw bytes are mirrored to this app's stderr as before. Each line goes to unified logging and is appended to the core's `minga.log` as soon as it is read, so output from a core that never connects, or exits during startup, is still on disk. Startup compile records on stderr go to `onStartupCompile` instead of the log.
package enum CoreOutputRelay {
    package enum Stream: String, Sendable {
        case stdout
        case stderr
    }

    static func relay(
        _ handle: FileHandle,
        stream: Stream,
        logURL: URL?,
        startup: StartupOutput,
        onStartupCompile: (@Sendable (String?) -> Void)? = nil
    ) {
        Thread.detachNewThread { [weak startup] in
            defer { try? handle.close() }
            let log = logURL.flatMap(CoreOutputLog.init(url:))
            var records = StartupCompileRecords()
            var lines = startup.map(CoreOutputLines.init(startup:)) ?? CoreOutputLines()
            let report: (String) -> Void = { [weak startup] line in
                let message = "Editor core \(stream.rawValue): \(line)"
                beamLog.info("\(message, privacy: .private)")
                log?.append(message, recordingIn: startup)
            }
            var buffer = Data(count: 4096)
            while true {
                // A pipe read must return as soon as bytes arrive, not wait for a full buffer.
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count)
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                let data = buffer.prefix(count)
                if let onStartupCompile {
                    records.consume(data, deliver: onStartupCompile)
                }
                lines.consume(data, deliver: report)
                try? FileHandle.standardError.write(contentsOf: data)
            }
            lines.finish(deliver: report)
        }
    }
}

/// Appends the core's output lines to its `minga.log`, the file the BEAM's own logger writes in connected mode.
///
/// The file is opened with `O_APPEND`, and each line is one `write`, so lines from both relays and the BEAM's logger interleave whole instead of overwriting each other.
package final class CoreOutputLog {
    private let descriptor: Int32
    private let destination: URL
    private var recordedWrite = false
    private let timestamps: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = .current
        return formatter
    }()

    /// The log the core uses for the launch environment: `$XDG_DATA_HOME/minga/minga.log`, else `$HOME/.local/share/minga/minga.log`, as `Minga.UserPaths.data_dir/0` resolves it. Nil when the environment names neither, so a launch without a home writes nowhere rather than into this app's home.
    package static func url(environment: [String: String]) -> URL? {
        let root: URL
        if let data = environment["XDG_DATA_HOME"], data.hasPrefix("/") {
            root = URL(fileURLWithPath: data, isDirectory: true)
        } else if let home = environment["HOME"], home.hasPrefix("/") {
            root = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".local/share", isDirectory: true)
        } else {
            return nil
        }
        return root.appendingPathComponent("minga", isDirectory: true).appendingPathComponent("minga.log")
    }

    /// Opens the log for appending, creating its directory; nil, with a unified-logging warning, when it cannot.
    package init?(url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            beamLog.warning("Cannot create the editor core log directory: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NONBLOCK, 0o644)
        guard descriptor >= 0 else {
            beamLog.warning("Cannot open the editor core log: \(String(cString: strerror(errno)), privacy: .public)")
            return nil
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            return nil
        }
        destination = url
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)
    }

    /// Writes one timestamped line in the BEAM logger's format.
    func append(_ message: String, recordingIn startup: StartupOutput?) {
        var bytes = Array("\(timestamps.string(from: Date())) info: \(message)\n".utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeMutableBytes { Darwin.write(descriptor, $0.baseAddress! + offset, $0.count - offset) }
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { return }
            offset += written
        }
        // O_APPEND advances this descriptor's own offset, independently of
        // later appends by the other relay or the BEAM logger.
        guard !recordedWrite, let startup else { return }
        let end = lseek(descriptor, 0, SEEK_CUR)
        guard end >= bytes.count else { return }
        startup.recordWrite(to: destination, descriptor: descriptor, offset: end - off_t(bytes.count), bytes: bytes)
        recordedWrite = true
    }
}
