import AppKit
import SwiftUI

/// Native External Tools (MCP) settings tab for configuring Minga's BEAM MCP server
/// and connecting external harnesses (Claude Code, Codex, Antigravity, pi, omp, Cursor).
public struct ExternalToolsSettingsView: View {
    public init(state: SettingsState) {
        self.state = state
    }

    @Bindable var state: SettingsState
    @Environment(\.colorScheme) private var colorScheme
    @State private var showManualSetup: Bool = false
    @State private var copiedLabel: String?

    private var toolsState: ExternalToolsSettingsState {
        state.externalToolsState
    }

    public var body: some View {
        Form {
            serverSection
            harnessesSection
            manualSection
        }
        .formStyle(.grouped)
        .task(id: toolsState.selectedScope) {
            await toolsState.refresh()
        }
    }

    private var serverSection: some View {
        Section {
            Picker("Server Mode", selection: Binding(
                get: { state.mcpServerMode },
                set: { mode in
                    state.mcpServerMode = mode
                    state.update(key: "mcp_server", value: .atom(mode.rawValue))
                }
            )) {
                ForEach(SettingsMCPServerMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: Spacing.sm) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(state.mcpServerMode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Minga MCP Server")
        }
    }

    private var harnessesSection: some View {
        Section {
            HStack(spacing: Spacing.sm) {
                Picker("Scope", selection: Binding(
                    get: { toolsState.selectedScope },
                    set: { toolsState.selectedScope = $0 }
                )) {
                    ForEach(ExternalToolsSettingsState.Scope.allCases) { scope in
                        Text(scope.label).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)

                Spacer()

                Button {
                    Task { await toolsState.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(toolsState.isLoading || toolsState.isApplying)

                Button("Connect All") {
                    Task { await toolsState.connectAllDetected() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(toolsState.connectableDetectedIDs.isEmpty || toolsState.isApplying)
            }

            if let errorMessage = toolsState.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .systemOrange))
            }

            if let statusMessage = toolsState.statusMessage {
                Label(statusMessage, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .systemGreen))
            }

            if toolsState.isLoading && toolsState.report == nil {
                HStack(spacing: Spacing.sm) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking installed external tools...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(toolsState.displayedHarnesses) { harness in
                    harnessRow(harness)
                }
            }
        } header: {
            Text("External Harnesses")
        }
    }

    private func harnessRow(_ harness: MCPHarnessReport) -> some View {
        let isApplying = toolsState.applyingHarnessIDs.contains(harness.id)
        let isRegistered = toolsState.isRegisteredInSelectedScope(harness)
        let cliMissing = harness.kind == "cli" && !harness.cliAvailable

        return VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .center, spacing: Spacing.md) {
                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    HStack(spacing: Spacing.sm) {
                        Text(harness.name)
                            .fontWeight(.medium)

                        statusBadge(harness: harness, isRegistered: isRegistered)
                    }

                    if !harness.target.isEmpty {
                        Text(MCPBridgeLocator.abbreviateHome(harness.target))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(harness.target)
                    }
                }

                Spacer()

                if isApplying {
                    ProgressView()
                        .controlSize(.small)
                } else if cliMissing {
                    if let cmd = toolsState.cliCommandString(for: harness) {
                        Button(copiedLabel == harness.id ? "Copied" : "Copy Command") {
                            copyToClipboard(cmd, label: harness.id)
                        }
                        .controlSize(.small)
                    }
                } else {
                    Button(isRegistered ? "Reconnect" : "Connect") {
                        Task { await toolsState.connect(harnessID: harness.id) }
                    }
                    .controlSize(.small)
                    .disabled(toolsState.isApplying)
                }
            }

            if cliMissing {
                Text("\(harness.id) CLI was not found on PATH. Install the CLI or copy the command above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let rowError = toolsState.harnessErrors[harness.id] {
                Text(rowError)
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .systemRed))
            }
        }
        .padding(.vertical, Spacing.hairline)
    }

    @ViewBuilder
    private func statusBadge(harness: MCPHarnessReport, isRegistered: Bool) -> some View {
        if isRegistered {
            badge("Connected", color: Color(nsColor: .systemGreen))
        } else if harness.kind == "cli" && !harness.cliAvailable {
            badge("CLI not found", color: Color(nsColor: .systemOrange))
        } else if harness.detected {
            badge("Ready", color: Color.accentColor)
        } else {
            badge("Not detected", color: .secondary)
        }
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.hairline)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private var manualSection: some View {
        Section {
            DisclosureGroup("Manual Setup & Diagnostics", isExpanded: $showManualSetup) {
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    HStack {
                        Text("Generic .mcp.json entry")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(copiedLabel == "json-snippet" ? "Copied" : "Copy JSON") {
                            copyToClipboard(toolsState.manualJSONSnippet, label: "json-snippet")
                        }
                        .controlSize(.small)
                    }

                    Text(toolsState.manualJSONSnippet)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(Spacing.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Radius.md))

                    Divider()

                    HStack {
                        Text("Diagnostics")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(toolsState.isRunningDoctor ? "Running..." : "Run Doctor") {
                            Task { await toolsState.runDoctor() }
                        }
                        .controlSize(.small)
                        .disabled(toolsState.isRunningDoctor)
                    }

                    if let doctorOutput = toolsState.doctorOutput {
                        ScrollView {
                            Text(doctorOutput)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .modernOverlayScrollbars(isLightSurface: colorScheme == .light)
                        }
                        .frame(maxHeight: 140)
                        .padding(Spacing.sm)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Radius.md))
                    }
                }
                .padding(.top, Spacing.xs)
            }
        }
    }

    private var statusColor: Color {
        switch state.mcpServerMode {
        case .off: return .secondary
        case .readOnly, .sessions: return Color(nsColor: .systemGreen)
        }
    }

    private func copyToClipboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedLabel = label
    }
}

#Preview("External Tools Settings") {
    let state = SettingsState()
    state.isLoading = false
    state.mcpServerMode = .readOnly
    state.externalToolsState.report = MCPSetupReport(
        ok: true,
        applied: false,
        scope: "user",
        projectDir: "/Users/alice/code/minga",
        mingaBin: "/Applications/Minga.app/Contents/Resources/bin/minga",
        config: MCPConfigStatus(
            path: "/Users/alice/.config/minga/config.exs",
            exists: true,
            mcpServer: "read_only",
            configured: true,
            enabled: true,
            source: "config.exs"
        ),
        harnesses: [
            MCPHarnessReport(
                id: "claude",
                name: "Claude Code",
                kind: "cli",
                detected: true,
                cliAvailable: true,
                cliPath: "/opt/homebrew/bin/claude",
                scopes: ["user", "project"],
                selectedScope: "user",
                target: "/Users/alice/.claude.json",
                registered: true,
                registeredScopes: ["user"],
                status: "planned"
            ),
            MCPHarnessReport(
                id: "antigravity",
                name: "Antigravity",
                kind: "json",
                detected: true,
                cliAvailable: true,
                cliPath: "/usr/local/bin/agy",
                scopes: ["user", "project"],
                selectedScope: "user",
                target: "/Users/alice/.gemini/config/mcp_config.json",
                registered: false,
                status: "planned"
            ),
            MCPHarnessReport(
                id: "codex",
                name: "Codex",
                kind: "cli",
                detected: true,
                cliAvailable: false,
                scopes: ["user"],
                selectedScope: "user",
                target: "/Users/alice/.codex/config.toml",
                command: "codex mcp add minga -- /Applications/Minga.app/Contents/Resources/bin/minga mcp",
                registered: false,
                status: "planned"
            ),
        ]
    )
    return ExternalToolsSettingsView(state: state)
        .frame(width: 560, height: 480)
}
