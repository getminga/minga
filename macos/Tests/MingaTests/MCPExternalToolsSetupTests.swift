import Foundation
import Testing

@Suite("MCP external tools setup")
struct MCPExternalToolsSetupTests {
    @Test("decodes minga-mcp setup --json payload and selects detected user harnesses")
    func decodesSetupReportAndSelectsHarnesses() throws {
        let json = """
        {
          "ok": true,
          "applied": false,
          "scope": "user",
          "project_dir": "/tmp/project",
          "minga_bin": "/Applications/Minga.app/Contents/Resources/bin/minga",
          "config": {
            "path": "/Users/alice/.config/minga/config.exs",
            "exists": false,
            "mcp_server": "off",
            "configured": false,
            "enabled": false,
            "source": "default"
          },
          "harnesses": [
            {
              "id": "claude",
              "name": "Claude Code",
              "kind": "cli",
              "detected": true,
              "cli_available": true,
              "cli_path": "/usr/local/bin/claude",
              "scopes": ["user", "project"],
              "selected_scope": "user",
              "target": "/Users/alice/.claude.json",
              "command": "claude mcp add --scope user minga -- /Applications/Minga.app/Contents/Resources/bin/minga mcp",
              "args": ["claude", "mcp", "add", "--scope", "user", "minga", "--", "/Applications/Minga.app/Contents/Resources/bin/minga", "mcp"],
              "registered": false,
              "status": "planned"
            },
            {
              "id": "codex",
              "name": "Codex",
              "kind": "cli",
              "detected": false,
              "cli_available": false,
              "scopes": ["user"],
              "selected_scope": "user",
              "target": "/Users/alice/.codex/config.toml",
              "registered": false,
              "status": "planned"
            },
            {
              "id": "json",
              "name": "Project .mcp.json",
              "kind": "json",
              "detected": true,
              "cli_available": false,
              "scopes": ["project"],
              "selected_scope": "project",
              "target": "/tmp/project/.mcp.json",
              "registered": false,
              "status": "planned"
            }
          ]
        }
        """

        let report = try JSONDecoder().decode(MCPSetupReport.self, from: Data(json.utf8))
        #expect(report.ok)
        #expect(!report.config.enabled)
        #expect(report.config.mcpServer == "off")
        #expect(report.harnesses.count == 3)

        let selectable = MCPExternalToolsCoordinator.selectableHarnesses(from: report)
        #expect(selectable.map(\.id) == ["claude"])
    }

    @Test("formats apply results with mcp_server :off guidance when disabled")
    func formatsResultMessageWithDisabledNotice() throws {
        let json = """
        {
          "ok": false,
          "applied": true,
          "scope": "user",
          "project_dir": "/tmp/project",
          "minga_bin": "/Applications/Minga.app/Contents/Resources/bin/minga",
          "config": {
            "path": "/Users/alice/.config/minga/config.exs",
            "exists": false,
            "mcp_server": "off",
            "configured": false,
            "enabled": false,
            "source": "default"
          },
          "harnesses": [
            {
              "id": "claude",
              "name": "Claude Code",
              "kind": "cli",
              "detected": true,
              "cli_available": true,
              "scopes": ["user", "project"],
              "selected_scope": "user",
              "target": "/Users/alice/.claude.json",
              "registered": true,
              "status": "configured"
            },
            {
              "id": "codex",
              "name": "Codex",
              "kind": "cli",
              "detected": true,
              "cli_available": false,
              "scopes": ["user"],
              "selected_scope": "user",
              "target": "/Users/alice/.codex/config.toml",
              "registered": false,
              "status": "failed",
              "error": "codex CLI not found on PATH"
            }
          ]
        }
        """

        let report = try JSONDecoder().decode(MCPSetupReport.self, from: Data(json.utf8))
        let formatted = MCPExternalToolsCoordinator.formatResultMessage(report: report)
        #expect(formatted.title == "External Tools Partially Connected")
        #expect(formatted.body.contains("Claude Code"))
        #expect(formatted.body.contains("codex CLI not found on PATH"))
        #expect(formatted.body.contains("set :mcp_server, :read_only"))
    }

    @Test("locates bundled minga-mcp before PATH fallback")
    func locatesBundledExecutable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("minga-mcp-locator-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let resourcesDir = root.appendingPathComponent("Minga.app/Contents/Resources", isDirectory: true)
        let binDir = resourcesDir.appendingPathComponent("bin", isDirectory: true)
        let pathDir = root.appendingPathComponent("path", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pathDir, withIntermediateDirectories: true)

        let bundledMCP = binDir.appendingPathComponent("minga-mcp")
        let pathMCP = pathDir.appendingPathComponent("minga-mcp")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: bundledMCP)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: pathMCP)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundledMCP.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pathMCP.path)

        let resolved = MCPBridgeLocator.resolveExecutable(
            bundleResourceURL: resourcesDir,
            bundleURL: root.appendingPathComponent("Minga.app", isDirectory: true),
            environment: ["PATH": pathDir.path]
        )
        #expect(resolved?.path == bundledMCP.path)
    }

    @Test("command runner surfaces JSON error envelopes")
    func commandRunnerSurfacesErrorEnvelope() async throws {
        let runner = MCPSetupCommandRunner { _, _ in
            let errJSON = #"{"ok":false,"error":"unknown harness \"bogus\""}"#
            return (1, Data(errJSON.utf8), Data())
        }

        await #expect(throws: MCPSetupProcessError.commandFailed("unknown harness \"bogus\"")) {
            _ = try await runner.applySetup(
                executableURL: URL(fileURLWithPath: "/tmp/minga-mcp"),
                targets: ["bogus"]
            )
        }
    }
}
