import Foundation
import MingaProtocol
import MingaUI
import Testing

@Suite("MCP external tools setup")
struct MCPExternalToolsSetupTests {
    @Test("decodes minga-mcp setup --json payload including Antigravity and filters by scope")
    @MainActor
    func decodesSetupReportAndFiltersHarnesses() async throws {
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
              "cli_path": "/opt/homebrew/bin/claude",
              "scopes": ["user", "project"],
              "selected_scope": "user",
              "target": "/Users/alice/.claude.json",
              "command": "claude mcp add --scope user minga -- /Applications/Minga.app/Contents/Resources/bin/minga mcp",
              "args": ["claude", "mcp", "add", "--scope", "user", "minga", "--", "/Applications/Minga.app/Contents/Resources/bin/minga", "mcp"],
              "registered": false,
              "status": "planned"
            },
            {
              "id": "antigravity",
              "name": "Antigravity",
              "kind": "json",
              "detected": true,
              "cli_available": false,
              "scopes": ["user", "project"],
              "selected_scope": "user",
              "target": "/Users/alice/.gemini/config/mcp_config.json",
              "registered": false,
              "status": "planned"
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
              "command": "codex mcp add minga -- /Applications/Minga.app/Contents/Resources/bin/minga mcp",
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

        let runner = MCPSetupCommandRunner { _, _ in
            (0, Data(json.utf8), Data())
        }
        let state = ExternalToolsSettingsState(
            runner: runner,
            resolveExecutable: { URL(fileURLWithPath: "/tmp/minga-mcp") }
        )

        await state.refresh()

        #expect(state.errorMessage == nil)
        #expect(state.displayedHarnesses.map(\.id) == ["claude", "antigravity", "codex"])
        #expect(state.connectableDetectedIDs == ["claude", "antigravity"])
    }

    @Test("merges login shell PATH and standard macOS developer directories")
    func mergesLoginShellAndStandardToolDirs() {
        let merged = ShellEnvironmentPathResolver.mergedPATH(
            currentPATH: "/usr/bin:/bin",
            loginShellPATH: "/Users/alice/.asdf/shims:/usr/bin",
            homeDirectory: "/Users/alice"
        )
        let components = merged.split(separator: ":").map(String.init)
        #expect(components.first == "/Users/alice/.asdf/shims")
        #expect(components.contains("/opt/homebrew/bin"))
        #expect(components.contains("/Users/alice/.local/bin"))
        #expect(components.filter { $0 == "/usr/bin" }.count == 1)
    }

    @Test("abbreviates home directory in displayed config paths")
    func abbreviatesHomePath() {
        #expect(
            MCPBridgeLocator.abbreviateHome(
                "/Users/alice/.gemini/config/mcp_config.json",
                homeDirectory: "/Users/alice"
            ) == "~/.gemini/config/mcp_config.json"
        )
        #expect(
            MCPBridgeLocator.abbreviateHome(
                "/tmp/project/.mcp.json",
                homeDirectory: "/Users/alice"
            ) == "/tmp/project/.mcp.json"
        )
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

    @Test("SettingsState applies mcp_server option updates from ConfigState")
    @MainActor
    func appliesMCPServerSetting() {
        let state = SettingsState()
        let configState = Wire.ConfigState(
            options: ["mcp_server": .atom("sessions")],
            themePreviews: [],
            keybindings: []
        )
        state.apply(configState: configState)
        #expect(state.mcpServerMode == .sessions)
    }
}
