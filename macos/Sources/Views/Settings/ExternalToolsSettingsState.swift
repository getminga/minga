import Foundation
import Observation
import os

/// Minga `:mcp_server` configuration state reported by `minga-mcp setup --json`.
nonisolated public struct MCPConfigStatus: Codable, Equatable, Sendable {
    public let path: String
    public let exists: Bool
    public let mcpServer: String
    public let configured: Bool
    public let enabled: Bool
    public let source: String

    enum CodingKeys: String, CodingKey {
        case path
        case exists
        case mcpServer = "mcp_server"
        case configured
        case enabled
        case source
    }

    public init(
        path: String,
        exists: Bool,
        mcpServer: String,
        configured: Bool,
        enabled: Bool,
        source: String
    ) {
        self.path = path
        self.exists = exists
        self.mcpServer = mcpServer
        self.configured = configured
        self.enabled = enabled
        self.source = source
    }
}

/// Detection, registration, and apply outcome for one external MCP harness.
nonisolated public struct MCPHarnessReport: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let kind: String
    public let detected: Bool
    public let cliAvailable: Bool
    public let cliPath: String?
    public let scopes: [String]
    public let selectedScope: String
    public let target: String
    public let command: String?
    public let args: [String]?
    public let registered: Bool
    public let registeredScopes: [String]?
    public let status: String
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case kind
        case detected
        case cliAvailable = "cli_available"
        case cliPath = "cli_path"
        case scopes
        case selectedScope = "selected_scope"
        case target
        case command
        case args
        case registered
        case registeredScopes = "registered_scopes"
        case status
        case error
    }

    public init(
        id: String,
        name: String,
        kind: String,
        detected: Bool,
        cliAvailable: Bool,
        cliPath: String? = nil,
        scopes: [String],
        selectedScope: String,
        target: String,
        command: String? = nil,
        args: [String]? = nil,
        registered: Bool,
        registeredScopes: [String]? = nil,
        status: String,
        error: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.detected = detected
        self.cliAvailable = cliAvailable
        self.cliPath = cliPath
        self.scopes = scopes
        self.selectedScope = selectedScope
        self.target = target
        self.command = command
        self.args = args
        self.registered = registered
        self.registeredScopes = registeredScopes
        self.status = status
        self.error = error
    }
}

/// Structured JSON payload returned by `minga-mcp setup --json`.
nonisolated public struct MCPSetupReport: Codable, Equatable, Sendable {
    public let ok: Bool
    public let applied: Bool
    public let scope: String
    public let projectDir: String
    public let mingaBin: String
    public let config: MCPConfigStatus
    public let harnesses: [MCPHarnessReport]

    enum CodingKeys: String, CodingKey {
        case ok
        case applied
        case scope
        case projectDir = "project_dir"
        case mingaBin = "minga_bin"
        case config
        case harnesses
    }

    public init(
        ok: Bool,
        applied: Bool,
        scope: String,
        projectDir: String,
        mingaBin: String,
        config: MCPConfigStatus,
        harnesses: [MCPHarnessReport]
    ) {
        self.ok = ok
        self.applied = applied
        self.scope = scope
        self.projectDir = projectDir
        self.mingaBin = mingaBin
        self.config = config
        self.harnesses = harnesses
    }
}

nonisolated private struct MCPSetupErrorEnvelope: Codable, Sendable {
    let ok: Bool
    let error: String
}

/// Errors produced when locating or executing `minga-mcp`.
nonisolated public enum MCPSetupProcessError: Error, LocalizedError, Sendable, Equatable {
    case binaryNotFound
    case commandFailed(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Could not find the bundled minga-mcp binary inside Minga.app or on PATH."
        case .commandFailed(let message):
            return message
        case .invalidResponse(let detail):
            return "minga-mcp returned an unexpected response: \(detail)"
        }
    }
}

/// Resolves user login-shell `PATH` and standard macOS developer tool directories
/// so GUI-launched `Minga.app` finds CLI harnesses (`claude`, `codex`, `pi`, `agy`).
nonisolated public enum ShellEnvironmentPathResolver {
    private static let cachedLoginShellPATH = OSAllocatedUnfairLock<String?>(initialState: nil)

    public static func standardToolDirectories(homeDirectory: String) -> [String] {
        var dirs = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
        ]
        if !homeDirectory.isEmpty {
            let trimmed = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
            dirs.append(contentsOf: [
                "\(trimmed)/.local/bin",
                "\(trimmed)/.bun/bin",
                "\(trimmed)/.cargo/bin",
                "\(trimmed)/.asdf/shims",
                "\(trimmed)/.mise/shims",
                "\(trimmed)/.volta/bin",
                "\(trimmed)/.npm-global/bin",
                "\(trimmed)/.yarn/bin",
                "\(trimmed)/bin",
                "\(trimmed)/go/bin",
            ])
        }
        return dirs
    }

    public static func mergedPATH(
        currentPATH: String?,
        loginShellPATH: String?,
        homeDirectory: String
    ) -> String {
        var seen: Set<String> = []
        var result: [String] = []

        let sources = [
            loginShellPATH ?? "",
            currentPATH ?? "",
            standardToolDirectories(homeDirectory: homeDirectory).joined(separator: ":"),
        ]

        for source in sources where !source.isEmpty {
            for component in source.split(separator: ":") {
                let dir = String(component)
                if !dir.isEmpty, seen.insert(dir).inserted {
                    result.append(dir)
                }
            }
        }

        return result.joined(separator: ":")
    }

    public static func resolvedEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> [String: String] {
        var env = base
        let loginPATH = resolveLoginShellPATH(base: base)
        env["PATH"] = mergedPATH(
            currentPATH: base["PATH"],
            loginShellPATH: loginPATH,
            homeDirectory: homeDirectory
        )
        return env
    }

    private static func resolveLoginShellPATH(base: [String: String]) -> String? {
        if let cached = cachedLoginShellPATH.withLock({ $0 }) {
            return cached.isEmpty ? nil : cached
        }

        let shell = base["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-lc", "printf %s \"$PATH\""]

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let semaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            semaphore.signal()
        }

        do {
            try process.run()
        } catch {
            cachedLoginShellPATH.withLock { $0 = "" }
            return nil
        }

        if semaphore.wait(timeout: .now() + .seconds(2)) == .timedOut {
            process.terminate()
            cachedLoginShellPATH.withLock { $0 = "" }
            return nil
        }

        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let resolved = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        cachedLoginShellPATH.withLock { $0 = resolved }
        return resolved.isEmpty ? nil : resolved
    }
}

/// Resolves the `minga-mcp` helper inside the app bundle or on `PATH`.
nonisolated public enum MCPBridgeLocator {
    public static func resolveExecutable(
        bundleResourceURL: URL? = Bundle.main.resourceURL,
        bundleURL: URL = Bundle.main.bundleURL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        if let override = environment["MINGA_MCP_BIN"], !override.isEmpty,
           fileManager.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override)
        }

        var candidates: [URL] = []
        if let bundleResourceURL {
            candidates.append(bundleResourceURL.appendingPathComponent("bin/minga-mcp"))
        }
        candidates.append(bundleURL.appendingPathComponent("Contents/Resources/bin/minga-mcp"))

        if let releaseLibDir = bundleResourceURL?.appendingPathComponent("release/lib"),
           let entries = try? fileManager.contentsOfDirectory(
               at: releaseLibDir,
               includingPropertiesForKeys: nil,
               options: [.skipsHiddenFiles]
           ) {
            for entry in entries where entry.lastPathComponent.hasPrefix("minga-") {
                candidates.append(entry.appendingPathComponent("priv/minga-mcp"))
            }
        }

        let mergedPath = ShellEnvironmentPathResolver.mergedPATH(
            currentPATH: environment["PATH"],
            loginShellPATH: nil,
            homeDirectory: NSHomeDirectory()
        )
        for dir in mergedPath.split(separator: ":") {
            candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("minga-mcp"))
        }

        return candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    public static func abbreviateHome(
        _ path: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        guard !homeDirectory.isEmpty else { return path }
        let normalizedHome = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        if path == normalizedHome {
            return "~"
        }
        if path.hasPrefix(normalizedHome + "/") {
            return "~" + path.dropFirst(normalizedHome.count)
        }
        return path
    }
}

/// Asynchronous runner for `minga-mcp` subcommands, never blocking the main actor.
nonisolated public struct MCPSetupCommandRunner: Sendable {
    public typealias Execute = @Sendable (_ executableURL: URL, _ arguments: [String]) async throws -> (status: Int32, stdout: Data, stderr: Data)

    public let execute: Execute

    public init(_ execute: @escaping Execute) {
        self.execute = execute
    }

    public static let live = MCPSetupCommandRunner { executableURL, arguments in
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = ShellEnvironmentPathResolver.resolvedEnvironment()

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading

        let stdoutTask = Task.detached(priority: .userInitiated) {
            outHandle.readDataToEndOfFile()
        }
        let stderrTask = Task.detached(priority: .userInitiated) {
            errHandle.readDataToEndOfFile()
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in
                continuation.resume()
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }

        let stdoutData = await stdoutTask.value
        let stderrData = await stderrTask.value
        return (process.terminationStatus, stdoutData, stderrData)
    }

    public func fetchSetupReport(executableURL: URL, scope: String = "user") async throws -> MCPSetupReport {
        try await runJSON(executableURL: executableURL, arguments: ["setup", "--scope", scope, "--json"])
    }

    public func applySetup(executableURL: URL, targets: [String], scope: String = "user") async throws -> MCPSetupReport {
        var args = ["setup"]
        args.append(contentsOf: targets)
        args.append(contentsOf: ["--scope", scope, "--apply", "--json"])
        return try await runJSON(executableURL: executableURL, arguments: args)
    }

    public func runDoctor(executableURL: URL) async throws -> String {
        let result = try await execute(executableURL, ["doctor"])
        let stdoutText = String(data: result.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stderrText = String(data: result.stderr, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let combined = [stdoutText, stderrText].filter { !$0.isEmpty }.joined(separator: "\n")
        return combined.isEmpty ? "minga-mcp doctor returned no output (exit \(result.status))." : combined
    }

    private func runJSON(executableURL: URL, arguments: [String]) async throws -> MCPSetupReport {
        let result = try await execute(executableURL, arguments)
        let decoder = JSONDecoder()

        if !result.stdout.isEmpty,
           let report = try? decoder.decode(MCPSetupReport.self, from: result.stdout) {
            return report
        }

        if !result.stdout.isEmpty,
           let envelope = try? decoder.decode(MCPSetupErrorEnvelope.self, from: result.stdout) {
            throw MCPSetupProcessError.commandFailed(envelope.error)
        }

        let stderrText = String(data: result.stderr, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stdoutText = String(data: result.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let combined = [stderrText, stdoutText].filter { !$0.isEmpty }.joined(separator: "\n")

        if result.status != 0 {
            throw MCPSetupProcessError.commandFailed(
                combined.isEmpty ? "minga-mcp exited with status \(result.status)." : combined
            )
        }

        throw MCPSetupProcessError.invalidResponse(combined.isEmpty ? "empty output" : combined)
    }
}

/// Observable state backing the External Tools (MCP) tab in Settings.
@Observable
public final class ExternalToolsSettingsState {
    public enum Scope: String, CaseIterable, Identifiable, Sendable {
        case user
        case project

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .user: return "User"
            case .project: return "Project"
            }
        }
    }

    public var report: MCPSetupReport?
    public var isLoading: Bool = false
    public var applyingHarnessIDs: Set<String> = []
    public var selectedScope: Scope = .user
    public var errorMessage: String?
    public var statusMessage: String?
    public var harnessErrors: [String: String] = [:]
    public var doctorOutput: String?
    public var isRunningDoctor: Bool = false

    private let runner: MCPSetupCommandRunner
    private let resolveExecutable: @Sendable () -> URL?

    public init(
        runner: MCPSetupCommandRunner = .live,
        resolveExecutable: @escaping @Sendable () -> URL? = { MCPBridgeLocator.resolveExecutable() }
    ) {
        self.runner = runner
        self.resolveExecutable = resolveExecutable
    }

    public var isApplying: Bool {
        !applyingHarnessIDs.isEmpty
    }

    public var displayedHarnesses: [MCPHarnessReport] {
        guard let report else { return [] }
        let scoped = report.harnesses.filter { harness in
            harness.scopes.contains(selectedScope.rawValue)
        }
        let detected = scoped.filter(\.detected)
        let undetected = scoped.filter { !$0.detected }
        return detected + undetected
    }

    public var connectableDetectedIDs: [String] {
        displayedHarnesses.compactMap { harness in
            guard harness.detected,
                  canConnect(harness),
                  !isRegisteredInSelectedScope(harness) else {
                return nil
            }
            return harness.id
        }
    }

    public var manualJSONSnippet: String {
        let bin = report?.mingaBin ?? "minga"
        let escaped = bin
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "mcpServers": {
            "minga": {
              "command": "\(escaped)",
              "args": ["mcp"]
            }
          }
        }
        """
    }

    public func canConnect(_ harness: MCPHarnessReport) -> Bool {
        harness.kind == "json" || harness.cliAvailable
    }

    public func isRegisteredInSelectedScope(_ harness: MCPHarnessReport) -> Bool {
        if let registeredScopes = harness.registeredScopes {
            return registeredScopes.contains(selectedScope.rawValue)
        }
        return harness.registered
    }

    public func cliCommandString(for harness: MCPHarnessReport) -> String? {
        if let command = harness.command, !command.isEmpty {
            return command
        }
        guard let args = harness.args, !args.isEmpty else { return nil }
        return args.map(Self.shellQuote).joined(separator: " ")
    }

    public func refresh() async {
        guard let executableURL = resolveExecutable() else {
            errorMessage = MCPSetupProcessError.binaryNotFound.localizedDescription
            report = nil
            return
        }

        isLoading = true
        errorMessage = nil

        do {
            let fetched = try await runner.fetchSetupReport(
                executableURL: executableURL,
                scope: selectedScope.rawValue
            )
            report = fetched
            isLoading = false
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    public func connect(harnessID: String) async {
        await applyTargets([harnessID])
    }

    public func connectAllDetected() async {
        let targets = connectableDetectedIDs
        guard !targets.isEmpty else { return }
        await applyTargets(targets)
    }

    public func runDoctor() async {
        guard let executableURL = resolveExecutable() else {
            doctorOutput = MCPSetupProcessError.binaryNotFound.localizedDescription
            return
        }

        isRunningDoctor = true
        do {
            doctorOutput = try await runner.runDoctor(executableURL: executableURL)
        } catch {
            doctorOutput = error.localizedDescription
        }
        isRunningDoctor = false
    }

    private func applyTargets(_ targets: [String]) async {
        guard let executableURL = resolveExecutable() else {
            errorMessage = MCPSetupProcessError.binaryNotFound.localizedDescription
            return
        }

        for id in targets {
            applyingHarnessIDs.insert(id)
            harnessErrors.removeValue(forKey: id)
        }
        errorMessage = nil
        statusMessage = nil

        do {
            let applied = try await runner.applySetup(
                executableURL: executableURL,
                targets: targets,
                scope: selectedScope.rawValue
            )
            for id in targets {
                applyingHarnessIDs.remove(id)
            }
            for harness in applied.harnesses {
                if let err = harness.error, !err.isEmpty {
                    harnessErrors[harness.id] = err
                }
            }
            if let refreshed = try? await runner.fetchSetupReport(
                executableURL: executableURL,
                scope: selectedScope.rawValue
            ) {
                report = refreshed
            } else {
                report = applied
            }
            let connectedNames = applied.harnesses
                .filter { $0.status == "configured" }
                .map(\.name)
            if !connectedNames.isEmpty {
                statusMessage = "Connected \(connectedNames.joined(separator: ", "))."
            }
        } catch {
            for id in targets {
                applyingHarnessIDs.remove(id)
            }
            errorMessage = error.localizedDescription
        }
    }

    private static func shellQuote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        let needsQuotes = value.contains { char in
            char.isWhitespace || "\"'\\$`!*?()[]{}<>|;&".contains(char)
        }
        guard needsQuotes else { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
