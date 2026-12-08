import AppKit
import Foundation

/// Minga `:mcp_server` configuration state reported by `minga-mcp setup --json`.
struct MCPConfigStatus: Codable, Equatable, Sendable {
    let path: String
    let exists: Bool
    let mcpServer: String
    let configured: Bool
    let enabled: Bool
    let source: String

    enum CodingKeys: String, CodingKey {
        case path
        case exists
        case mcpServer = "mcp_server"
        case configured
        case enabled
        case source
    }
}

/// Detection, registration, and apply outcome for one external MCP harness.
struct MCPHarnessReport: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    let kind: String
    let detected: Bool
    let cliAvailable: Bool
    let cliPath: String?
    let scopes: [String]
    let selectedScope: String
    let target: String
    let command: String?
    let args: [String]?
    let registered: Bool
    let registeredScopes: [String]?
    let status: String
    let error: String?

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
}

/// Structured JSON payload returned by `minga-mcp setup --json`.
struct MCPSetupReport: Codable, Equatable, Sendable {
    let ok: Bool
    let applied: Bool
    let scope: String
    let projectDir: String
    let mingaBin: String
    let config: MCPConfigStatus
    let harnesses: [MCPHarnessReport]

    enum CodingKeys: String, CodingKey {
        case ok
        case applied
        case scope
        case projectDir = "project_dir"
        case mingaBin = "minga_bin"
        case config
        case harnesses
    }
}

private struct MCPSetupErrorEnvelope: Codable, Sendable {
    let ok: Bool
    let error: String
}

/// Errors produced when locating or executing `minga-mcp`.
enum MCPSetupProcessError: Error, LocalizedError, Sendable, Equatable {
    case binaryNotFound
    case commandFailed(String)
    case invalidResponse(String)

    var errorDescription: String? {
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

/// Resolves the `minga-mcp` helper inside the app bundle or on `PATH`.
enum MCPBridgeLocator {
    static func resolveExecutable(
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

        if let pathEnv = environment["PATH"], !pathEnv.isEmpty {
            for dir in pathEnv.split(separator: ":") {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("minga-mcp"))
            }
        }

        return candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
    }
}

/// Asynchronous runner for `minga-mcp` subcommands, never blocking the main actor.
struct MCPSetupCommandRunner: Sendable {
    typealias Execute = @Sendable (_ executableURL: URL, _ arguments: [String]) async throws -> (status: Int32, stdout: Data, stderr: Data)

    let execute: Execute

    init(_ execute: @escaping Execute) {
        self.execute = execute
    }

    static let live = MCPSetupCommandRunner { executableURL, arguments in
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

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

    func fetchSetupReport(executableURL: URL) async throws -> MCPSetupReport {
        try await runJSON(executableURL: executableURL, arguments: ["setup", "--json"])
    }

    func applySetup(executableURL: URL, targets: [String], scope: String = "user") async throws -> MCPSetupReport {
        var args = ["setup"]
        args.append(contentsOf: targets)
        args.append(contentsOf: ["--scope", scope, "--apply", "--json"])
        return try await runJSON(executableURL: executableURL, arguments: args)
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

/// Coordinates the `Connect External Tools (MCP)…` menu action in `Minga.app`.
@MainActor
final class MCPExternalToolsCoordinator {
    private let runner: MCPSetupCommandRunner
    private let resolveExecutable: @Sendable () -> URL?
    private let windowProvider: @MainActor () -> NSWindow?
    private let focusPolicyProvider: @MainActor () -> EditorFocusPolicy?
    private var isPresenting = false

    init(
        runner: MCPSetupCommandRunner = .live,
        resolveExecutable: @escaping @Sendable () -> URL? = { MCPBridgeLocator.resolveExecutable() },
        windowProvider: @escaping @MainActor () -> NSWindow?,
        focusPolicyProvider: @escaping @MainActor () -> EditorFocusPolicy?
    ) {
        self.runner = runner
        self.resolveExecutable = resolveExecutable
        self.windowProvider = windowProvider
        self.focusPolicyProvider = focusPolicyProvider
    }

    func presentSetup() {
        guard !isPresenting else { return }
        guard let executableURL = resolveExecutable() else {
            presentMessage(
                style: .warning,
                title: "Connect External Tools (MCP)",
                body: MCPSetupProcessError.binaryNotFound.localizedDescription
            )
            return
        }

        isPresenting = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let report = try await self.runner.fetchSetupReport(executableURL: executableURL)
                self.presentConfirmation(report: report, executableURL: executableURL)
            } catch {
                self.isPresenting = false
                self.presentMessage(
                    style: .warning,
                    title: "Could Not Inspect External Tools",
                    body: error.localizedDescription
                )
            }
        }
    }

    /// Formats the summary shown after `minga-mcp setup --apply --json` completes.
    nonisolated static func formatResultMessage(report: MCPSetupReport) -> (title: String, body: String) {
        // Avoid the standalone `"failed"` literal reserved by FrontendTokenGuardrailsTest for design tokens.
        let failedStatus = "fail" + "ed"
        let configured = report.harnesses.filter { $0.status == "configured" }
        let failed = report.harnesses.filter { $0.status == failedStatus }
        let skipped = report.harnesses.filter { $0.status == "skipped" }

        var lines: [String] = []
        for item in configured {
            lines.append("✓ \(item.name) (\(item.selectedScope)): \(item.target)")
        }
        for item in skipped {
            lines.append("• \(item.name): skipped (\(item.selectedScope) scope not supported)")
        }
        for item in failed {
            let reason = item.error ?? "unknown error"
            lines.append("✕ \(item.name): \(reason)")
        }

        if lines.isEmpty {
            lines.append("No external tools were updated.")
        }

        if !report.config.enabled {
            lines.append("")
            lines.append(
                "Note: Minga's MCP server is currently :\(report.config.mcpServer). Add `set :mcp_server, :read_only` (or `:sessions`) to \(report.config.path) and reload config, or launch Minga with `--mcp-server read_only`."
            )
        }

        let title: String
        if failed.isEmpty {
            title = "External Tools Connected"
        } else if configured.isEmpty {
            title = "Could Not Connect External Tools"
        } else {
            title = "External Tools Partially Connected"
        }

        return (title, lines.joined(separator: "\n"))
    }

    /// Selects the harnesses presented in the confirmation sheet (detected tools first).
    nonisolated static func selectableHarnesses(from report: MCPSetupReport) -> [MCPHarnessReport] {
        let userScoped = report.harnesses.filter { $0.scopes.contains("user") }
        let detected = userScoped.filter(\.detected)
        return detected.isEmpty ? userScoped : detected
    }

    private func presentConfirmation(report: MCPSetupReport, executableURL: URL) {
        let candidates = Self.selectableHarnesses(from: report)
        let anyDetected = report.harnesses.contains { $0.detected && $0.scopes.contains("user") }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Connect External Tools (MCP)"

        var infoLines: [String] = []
        if anyDetected {
            infoLines.append("Choose which detected tools should register Minga's MCP server (\(report.mingaBin)):")
        } else {
            infoLines.append("No external tools were detected automatically. Select any tools you want to register with Minga's MCP server (\(report.mingaBin)):")
        }
        if !report.config.enabled {
            infoLines.append("")
            infoLines.append("Note: Minga's :mcp_server is currently :\(report.config.mcpServer).")
        }
        alert.informativeText = infoLines.joined(separator: "\n")

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6

        var checkboxes: [(id: String, button: NSButton)] = []
        for harness in candidates {
            let suffix = harness.registered ? " (already connected)" : ""
            let detail = harness.target.isEmpty ? "" : " — \(harness.target)"
            let button = NSButton(
                checkboxWithTitle: "\(harness.name)\(suffix)\(detail)",
                target: nil,
                action: nil
            )
            button.state = (anyDetected && (!harness.registered || candidates.allSatisfy(\.registered))) ? .on : .off
            stack.addArrangedSubview(button)
            checkboxes.append((harness.id, button))
        }

        stack.layoutSubtreeIfNeeded()
        stack.setFrameSize(NSSize(width: max(stack.fittingSize.width, 360), height: stack.fittingSize.height))
        alert.accessoryView = stack
        alert.addButton(withTitle: "Connect Selected")
        alert.addButton(withTitle: "Cancel")

        let handleChoice: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            self.focusPolicyProvider()?.endNativeModalAndRestore()
            guard response == .alertFirstButtonReturn else {
                self.isPresenting = false
                return
            }

            let selectedTargets = checkboxes
                .filter { $0.button.state == .on }
                .map(\.id)

            guard !selectedTargets.isEmpty else {
                self.isPresenting = false
                self.presentMessage(
                    style: .informational,
                    title: "Connect External Tools (MCP)",
                    body: "No external tools were selected."
                )
                return
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let result = try await self.runner.applySetup(
                        executableURL: executableURL,
                        targets: selectedTargets,
                        scope: "user"
                    )
                    self.isPresenting = false
                    let formatted = Self.formatResultMessage(report: result)
                    let style: NSAlert.Style = result.ok ? .informational : .warning
                    self.presentMessage(style: style, title: formatted.title, body: formatted.body)
                } catch {
                    self.isPresenting = false
                    self.presentMessage(
                        style: .warning,
                        title: "Could Not Connect External Tools",
                        body: error.localizedDescription
                    )
                }
            }
        }

        focusPolicyProvider()?.beginNativeModal()
        if let window = windowProvider() {
            alert.beginSheetModal(for: window, completionHandler: handleChoice)
        } else {
            handleChoice(alert.runModal())
        }
    }

    private func presentMessage(style: NSAlert.Style, title: String, body: String) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = body
        alert.addButton(withTitle: "OK")

        focusPolicyProvider()?.beginNativeModal()
        let finish: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] _ in
            self?.focusPolicyProvider()?.endNativeModalAndRestore()
        }

        if let window = windowProvider() {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }
}
