import MingaCore
import MingaUI
import SwiftUI
import MingaProtocol

@MainActor
extension PreviewRegistry {

    // MARK: - StatusBarView

    static func statusBarPreview() -> some View {
        statusBarView(width: 800)
    }

    static func statusBarView(width: CGFloat) -> some View {
        let state = StatusBarState()
        let theme = PreviewFixtures.theme()

        let leftSegments = [
            Wire.StatusBarSegment(id: 0, kind: "mode", text: " NORMAL ", fgColor: 0x000000, bgColor: 0x7AA2F7, attrs: 1, command: ""),
            Wire.StatusBarSegment(id: 1, kind: "filename", text: "editor.ex ●", fgColor: 0xC0CAF5, bgColor: 0x000000, attrs: 0, command: "buffer_list", compact: "editor.ex ●", label: "lib/minga_editor/editor.ex, unsaved", icon: "file", detail: "lib/minga_editor"),
            Wire.StatusBarSegment(id: 2, kind: "git", text: "main", fgColor: 0xBB9AF7, bgColor: 0x000000, attrs: 0, command: "git_branch_picker", drop: 4, label: "Branch main, 11 changed lines", icon: "branch"),
            Wire.StatusBarSegment(id: 3, kind: "errors", text: "1", fgColor: 0xF7768E, bgColor: 0x000000, attrs: 0, command: "diagnostic_list", label: "1 error", icon: "error"),
            Wire.StatusBarSegment(id: 4, kind: "warnings", text: "2", fgColor: 0xE0AF68, bgColor: 0x000000, attrs: 0, command: "diagnostic_list", drop: 6, label: "2 warnings", icon: "warning"),
            // Near-limit subscription usage: the BEAM sends this generic chip only at 80% or more.
            Wire.StatusBarSegment(id: 5, kind: "plan_limit", text: "Claude 82% · 5h", fgColor: 0xE0AF68, bgColor: 0x000000, attrs: 0, command: "agent_pick_model", icon: "plan_limit"),
        ]
        let rightSegments = [
            Wire.StatusBarSegment(id: 0, kind: "mcp", text: "MCP on · 1 client", fgColor: 0xC0CAF5, bgColor: 0x000000, attrs: 0, command: "mcp_popover_toggle", drop: 1, compact: "MCP on", label: "MCP server on · 1 client · click for details", icon: "mcp"),
            Wire.StatusBarSegment(id: 1, kind: "filetype", text: "Elixir", fgColor: 0xC0CAF5, bgColor: 0x000000, attrs: 0, command: "set_language", drop: 2, icon: "filetype"),
            Wire.StatusBarSegment(id: 2, kind: "position", text: "Ln 42, Col 9", fgColor: 0xC0CAF5, bgColor: 0x000000, attrs: 0, command: "goto_line", drop: 3),
        ]

        state.update(from: StatusBarUpdate(
            contentKind: 0, mode: 0, cursorLine: 42, cursorCol: 9,
            lineCount: 1250, flags: 0x02, lspStatus: 1, gitBranch: "main",
            message: "", filetype: "elixir", errorCount: 0, warningCount: 2,
            modelName: "", messageCount: 0, sessionStatus: 0,
            infoCount: 0, hintCount: 0, macroRecording: 0, parserStatus: 1, agentStatus: 0,
            activeToolName: "",
            gitAdded: 0, gitModified: 0, gitDeleted: 0,
            icon: "", iconColorR: 0x88, iconColorG: 0x57, iconColorB: 0xA6, filename: "editor.ex",
            backgroundSubagentCount: 0, backgroundSubagentLabel: "",
            modelineLeftSegments: leftSegments,
            modelineRightSegments: rightSegments
        ))

        return StatusBarView(state: state, sendAction: { _ in })
            .frame(width: width, height: 28)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - MCPStatusPopover (AstroDark, Catppuccin Frappé, Catppuccin Latte)

    static func mcpStatusPopoverPreview() -> some View {
        let frappe = mcpTheme(
            surface: 0x303446, surfaceBar: 0x292c3c, text: 0xc6d0f5, textMuted: 0x838ba7,
            border: 0x414559, focus: 0x8caaee, warning: 0xe5c890, done: 0xa6d189, modeFg: 0x232634
        )
        let astrodark = mcpTheme(
            surface: 0x1a1d23, surfaceBar: 0x111317, text: 0xadb0bb, textMuted: 0x777c89,
            border: 0x3a3e47, focus: 0x5eb7ff, warning: 0xd09214, done: 0x75ad47, modeFg: 0x111317
        )
        let latte = mcpTheme(
            surface: 0xeff1f5, surfaceBar: 0xe6e9ef, text: 0x4c4f69, textMuted: 0x6c6f85,
            border: 0xbcc0cc, focus: 0x1e66f5, warning: 0x694104, done: 0x388e25, modeFg: 0xeff1f5
        )
        return VStack(alignment: .leading, spacing: Spacing.lg) {
            HStack(alignment: .top, spacing: Spacing.lg) {
                mcpPreviewColumn(title: "Catppuccin Frappé", theme: frappe, control: false)
                mcpPreviewColumn(title: "AstroDark", theme: astrodark, control: true)
                mcpPreviewColumn(title: "Catppuccin Latte", theme: latte, control: false)
            }
            HStack(alignment: .top, spacing: Spacing.lg) {
                mcpPreviewColumn(title: "Frappé · Control", theme: frappe, control: true)
                mcpPreviewColumn(title: "Latte · Control", theme: latte, control: true)
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    Text("Narrow 360 pt (protected)")
                        .font(Typography.font(.caption, weight: .semibold))
                        .foregroundStyle(Color(white: 0.72))
                    mcpModelineBar(theme: frappe, control: true, width: 340)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.md))
                }
            }
        }
        .padding(Spacing.xl)
        .frame(width: 1120, height: 520, alignment: .topLeading)
        .background(Color(red: 0x23 / 255.0, green: 0x26 / 255.0, blue: 0x34 / 255.0))
    }

    private static func mcpTheme(
        surface: UInt32, surfaceBar: UInt32, text: UInt32, textMuted: UInt32,
        border: UInt32, focus: UInt32, warning: UInt32, done: UInt32, modeFg: UInt32
    ) -> ThemeColors {
        let colors: [UInt8: UInt32] = [
            GUI_COLOR_EDITOR_BG: surface,
            GUI_COLOR_EDITOR_FG: text,
            GUI_COLOR_POPUP_BG: surface,
            GUI_COLOR_POPUP_FG: text,
            GUI_COLOR_POPUP_BORDER: border,
            GUI_COLOR_MODELINE_BAR_BG: surfaceBar,
            GUI_COLOR_MODELINE_BAR_FG: text,
            GUI_COLOR_MODE_NORMAL_BG: focus,
            GUI_COLOR_MODE_NORMAL_FG: modeFg,
            GUI_COLOR_GUTTER_FG: textMuted,
            GUI_COLOR_GUTTER_WARNING_FG: warning,
            GUI_COLOR_AGENT_STATUS_DONE: done,
            GUI_COLOR_ACCENT: focus,
            0x7A: text, 0x7B: textMuted, 0x7C: surface, 0x7E: surfaceBar,
            0x7F: border, 0x80: focus, 0x76: warning, 0x75: done,
        ]
        let t = ThemeColors()
        t.applySlots(colors.sorted { $0.key < $1.key }.map { slot, rgb in
            (slot, UInt8((rgb >> 16) & 0xFF), UInt8((rgb >> 8) & 0xFF), UInt8(rgb & 0xFF))
        })
        return t
    }

    private static func mcpPreviewColumn(title: String, theme: ThemeColors, control: Bool) -> some View {
        let card = Wire.PopoverCard(
            surface: .mcpStatus,
            offer: 1,
            placement: .anchoredChrome,
            sizeHint: .compact,
            focused: true,
            flags: [.dismissOnOutsideClick, .noShadow],
            title: "MCP Server",
            subtitle: "1 client connected",
            badge: control ? "Command control" : "Connected",
            chromeAnchor: .modelineMcp,
            actions: [
                Wire.PopoverAction(actionID: "mcp_setup", label: "MCP Setup…", key: "", accessibilityLabel: "Open MCP Setup", tone: .none),
                Wire.PopoverAction(actionID: "mcp_stop", label: "Stop MCP", key: ":mcp-stop", accessibilityLabel: "Stop MCP server", tone: .warning),
                Wire.PopoverAction(actionID: "dismiss", label: "Dismiss", key: "esc", accessibilityLabel: "Dismiss MCP popover", tone: .muted),
            ],
            blocks: control ? [
                Wire.PopoverBlock(kind: .paragraph, tone: .warning, text: "An outside tool can run commands in Minga."),
                Wire.PopoverBlock(kind: .keyValue, label: "Mode", text: "sessions"),
                Wire.PopoverBlock(kind: .keyValue, label: "Clients", text: "1 client connected"),
                Wire.PopoverBlock(kind: .keyValue, label: "Grants", text: "agent_send, file_open"),
            ] : [
                Wire.PopoverBlock(kind: .keyValue, label: "Mode", text: "read_only"),
                Wire.PopoverBlock(kind: .keyValue, label: "Clients", text: "1 client connected"),
            ]
        )
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            Text(title)
                .font(Typography.font(.caption, weight: .semibold))
                .foregroundStyle(Color(white: 0.72))
            VStack(alignment: .trailing, spacing: Spacing.xs) {
                MCPStatusPopoverView(card: card) { _ in }
                    .clipShape(RoundedRectangle(cornerRadius: Radius.lg))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.lg)
                            .strokeBorder(theme.roleColor(.border).opacity(0.45), lineWidth: Spacing.pixel)
                    )
                    .environment(\.themeColors, theme)
                mcpModelineBar(theme: theme, control: control, width: 340)
            }
            .environment(\.themeColors, theme)
            .clipShape(RoundedRectangle(cornerRadius: Radius.md))
        }
    }

    private static func mcpModelineBar(theme: ThemeColors, control: Bool, width: CGFloat) -> some View {
        let state = StatusBarState()
        let left: [Wire.StatusBarSegment] = control ? [
            Wire.StatusBarSegment(id: 0, kind: "mode", text: "NORMAL", fgColor: 0, bgColor: 0, attrs: 1, command: ""),
            Wire.StatusBarSegment(id: 1, kind: "git", text: "main", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 4, icon: "branch"),
            Wire.StatusBarSegment(id: 2, kind: "mcp", text: "MCP control", fgColor: 0, bgColor: 0, attrs: 1, command: "mcp_popover_toggle", drop: 0, label: "An outside tool can run commands in Minga · :mcp-stop to stop", icon: "mcp"),
        ] : [
            Wire.StatusBarSegment(id: 0, kind: "mode", text: "NORMAL", fgColor: 0, bgColor: 0, attrs: 1, command: ""),
            Wire.StatusBarSegment(id: 1, kind: "git", text: "main", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 4, icon: "branch"),
        ]
        let right: [Wire.StatusBarSegment] = control ? [
            Wire.StatusBarSegment(id: 0, kind: "filetype", text: "elixir", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 2),
            Wire.StatusBarSegment(id: 1, kind: "position", text: "4:5", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 3),
        ] : [
            Wire.StatusBarSegment(id: 0, kind: "mcp", text: "MCP on · 1 client", fgColor: 0, bgColor: 0, attrs: 0, command: "mcp_popover_toggle", drop: 1, compact: "MCP on", label: "MCP server on · 1 client · click for details", icon: "mcp"),
            Wire.StatusBarSegment(id: 1, kind: "filetype", text: "elixir", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 2),
            Wire.StatusBarSegment(id: 2, kind: "position", text: "4:5", fgColor: 0, bgColor: 0, attrs: 0, command: "", drop: 3),
        ]
        state.update(from: StatusBarUpdate(
            contentKind: 0, mode: 0, cursorLine: 4, cursorCol: 5,
            lineCount: 20, flags: 0, lspStatus: 0, gitBranch: "main",
            message: "", filetype: "elixir", errorCount: 0, warningCount: 0,
            modelName: "", messageCount: 0, sessionStatus: 0,
            infoCount: 0, hintCount: 0, macroRecording: 0, parserStatus: 0, agentStatus: 0,
            activeToolName: "", gitAdded: 0, gitModified: 0, gitDeleted: 0,
            icon: "", iconColorR: 0, iconColorG: 0, iconColorB: 0, filename: "storyboard.ex",
            backgroundSubagentCount: 0, backgroundSubagentLabel: "",
            modelineLeftSegments: left, modelineRightSegments: right
        ))
        return StatusBarView(state: state, sendAction: { _ in })
            .frame(width: width, height: StatusBarView.height)
            .environment(\.themeColors, theme)
    }

    // MARK: - EmptyStateView (project home, #4056, #6094)

    static func emptyStatePreview() -> some View {
        let state = EmptyStateState()
        let theme = PreviewFixtures.theme()
        state.update(snapshot: PreviewFixtures.emptyStateProjectSnapshot())

        return EmptyStateView(state: state, sendAction: { _ in })
            .frame(width: 1200, height: 720)
            .background(theme.roleColor(.surface))
            .environment(theme)
    }

    static func emptyStateFirstRunPreview() -> some View {
        let state = EmptyStateState()
        let theme = PreviewFixtures.theme()
        state.update(snapshot: PreviewFixtures.emptyStateOutsideSnapshot())

        return EmptyStateView(state: state, sendAction: { _ in })
            .frame(width: 1200, height: 720)
            .background(theme.roleColor(.surface))
            .environment(theme)
    }

    // MARK: - NotificationCenterView

    static func notificationPreview() -> some View {
        let state = NotificationCenterState()
        let theme = PreviewFixtures.theme()
        let now = UInt64(Date().timeIntervalSince1970)
        state.update(rawNotifications: [
            Wire.EditorNotification(
                id: "notif-1",
                level: .info,
                flags: 0x01,
                createdAt: now,
                updatedAt: now,
                autoDismissMs: nil,
                title: "Extension loaded",
                body: "org-mode v0.3.0 activated for .org files",
                source: "Extensions",
                actions: [
                    Wire.NotificationAction(id: "configure", label: "Configure"),
                ]
            ),
        ])

        return NotificationCenterView(state: state, sendAction: { _ in }, bottomInset: 40)
            .frame(width: 800, height: 600)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - NotificationStack

    static func notificationStackPreview() -> some View {
        let state = NotificationCenterState()
        let theme = PreviewFixtures.theme()
        let now = UInt64(Date().timeIntervalSince1970)
        state.update(rawNotifications: [
            Wire.EditorNotification(
                id: "notif-info",
                level: .info,
                flags: 0x01,
                createdAt: now - 120,
                updatedAt: now - 120,
                autoDismissMs: nil,
                title: "Extension loaded",
                body: "org-mode v0.3.0 activated for .org files",
                source: "Extensions",
                actions: [
                    Wire.NotificationAction(id: "configure", label: "Configure"),
                ]
            ),
            Wire.EditorNotification(
                id: "notif-warning",
                level: .warning,
                flags: 0x01,
                createdAt: now - 60,
                updatedAt: now - 60,
                autoDismissMs: nil,
                title: "Formatter unavailable",
                body: "mix format could not be found in PATH. Code formatting is disabled.",
                source: "LSP",
                actions: [
                    Wire.NotificationAction(id: "install", label: "Install"),
                    Wire.NotificationAction(id: "dismiss", label: "Ignore"),
                ]
            ),
            Wire.EditorNotification(
                id: "notif-error",
                level: .error,
                flags: 0x01,
                createdAt: now - 30,
                updatedAt: now - 30,
                autoDismissMs: nil,
                title: "LSP crashed",
                body: "ElixirLS exited unexpectedly (exit code 1). Restart manually or wait for auto-recovery.",
                source: "Language Server",
                actions: [
                    Wire.NotificationAction(id: "restart", label: "Restart"),
                    Wire.NotificationAction(id: "logs", label: "View Logs"),
                ]
            ),
            Wire.EditorNotification(
                id: "notif-progress",
                level: .progress,
                flags: 0x00,
                createdAt: now,
                updatedAt: now,
                autoDismissMs: 5000,
                title: "Indexing workspace",
                body: "Scanning 1,284 files for symbols and references...",
                source: "Parser",
                actions: []
            ),
        ])

        return NotificationCenterView(state: state, sendAction: { _ in }, bottomInset: 40)
            .frame(width: 800, height: 600)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - NotificationOverflow

    static func notificationOverflowPreview() -> some View {
        let state = NotificationCenterState()
        let theme = PreviewFixtures.theme()
        let now = UInt64(Date().timeIntervalSince1970)

        state.update(rawNotifications: [
            Wire.EditorNotification(
                id: "notif-1",
                level: .error,
                flags: 0x01,
                createdAt: now - 120,
                updatedAt: now - 120,
                autoDismissMs: nil,
                title: "Build failed",
                body: "Compilation error in lib/minga/editor.ex:42 - undefined function render/1",
                source: "Compiler",
                actions: [
                    Wire.NotificationAction(id: "show", label: "Show Error"),
                    Wire.NotificationAction(id: "rebuild", label: "Rebuild"),
                ]
            ),
            Wire.EditorNotification(
                id: "notif-2",
                level: .warning,
                flags: 0x01,
                createdAt: now - 90,
                updatedAt: now - 90,
                autoDismissMs: nil,
                title: "Deprecation warning",
                body: "Minga.Buffer.read/1 is deprecated. Use Minga.Buffer.open/2 instead. This function will be removed in v2.0.",
                source: "Compiler",
                actions: []
            ),
            Wire.EditorNotification(
                id: "notif-3",
                level: .info,
                flags: 0x01,
                createdAt: now - 60,
                updatedAt: now - 60,
                autoDismissMs: nil,
                title: "Extension loaded",
                body: "org-mode v0.3.0 activated for .org files",
                source: "Extensions",
                actions: [
                    Wire.NotificationAction(id: "configure", label: "Configure"),
                ]
            ),
            Wire.EditorNotification(
                id: "notif-4",
                level: .success,
                flags: 0x01,
                createdAt: now - 45,
                updatedAt: now - 45,
                autoDismissMs: nil,
                title: "Tests passed",
                body: "42 tests, 0 failures",
                source: "ExUnit",
                actions: []
            ),
            Wire.EditorNotification(
                id: "notif-5",
                level: .progress,
                flags: 0x00,
                createdAt: now - 30,
                updatedAt: now - 30,
                autoDismissMs: nil,
                title: "LSP indexing",
                body: "Indexing project files (1,247 / 2,891)...",
                source: "ElixirLS",
                actions: []
            ),
            Wire.EditorNotification(
                id: "notif-6",
                level: .warning,
                flags: 0x01,
                createdAt: now - 15,
                updatedAt: now - 15,
                autoDismissMs: nil,
                title: "Git conflict detected",
                body: "lib/minga/buffer/process.ex has merge conflicts that must be resolved before committing",
                source: "Git",
                actions: [
                    Wire.NotificationAction(id: "resolve", label: "Open File"),
                ]
            ),
            Wire.EditorNotification(
                id: "notif-7",
                level: .error,
                flags: 0x01,
                createdAt: now - 5,
                updatedAt: now - 5,
                autoDismissMs: nil,
                title: "Agent tool error",
                body: "File write failed: permission denied for /etc/hosts. The agent cannot modify system files without elevated privileges.",
                source: "Agent",
                actions: [
                    Wire.NotificationAction(id: "retry", label: "Retry"),
                    Wire.NotificationAction(id: "dismiss", label: "Dismiss"),
                ]
            ),
        ])

        return NotificationCenterView(state: state, sendAction: { _ in }, bottomInset: 40)
            .frame(width: 800, height: 600)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - Output drawer

    static func outputDrawerPreview(title: String, empty: Bool = false, narrow: Bool = false) -> some View {
        let state = StructuredListState(surface: .output)
        let theme = PreviewFixtures.theme()
        let warnings = title == "Warnings"
        let rows: [Wire.StructuredListRow] = if empty {
            []
        } else if warnings {
            [
                .init(id: 3, glyph: .warning, tone: .warning, flags: [.tinted, .edgeMark, .actionable],
                      title: "Could not refresh Git status. Try opening Git status again.", badge: "Git", meta: "09:41:09"),
                .init(id: 4, glyph: .error, tone: .error, flags: [.tinted, .edgeMark],
                      title: "Tree-sitter parser failed to start", badge: "Parser", meta: "09:41:12"),
            ]
        } else {
            [
                .init(id: 1, glyph: .info, tone: .none, flags: [],
                      title: "Workspace index is ready.", badge: "Editor", meta: "09:41:02"),
                .init(id: 2, glyph: .info, tone: .none, flags: [],
                      title: "Snippet definitions reloaded.", badge: "Editor", meta: "09:41:04"),
                .init(id: 3, glyph: .warning, tone: .warning, flags: [.tinted, .edgeMark, .actionable],
                      title: "Could not refresh Git status. Try opening Git status again.", badge: "Git", meta: "09:41:09"),
                .init(id: 4, glyph: .error, tone: .error, flags: [.tinted, .edgeMark],
                      title: "elixir-ls failed to start",
                      subtitle: """
                      ** (ErlangError) Erlang error: :enoent
                          (elixir 1.20.5) lib/system.ex:1121: System.cmd/3
                      """,
                      badge: "LSP", meta: "09:41:18"),
            ]
        }
        var controls: [Wire.StructuredListControl] = [
            .init(kind: .filter, key: "l", label: "Levels", value: warnings ? "Warnings and errors" : "Info and up", actionID: "open_levels", accessibilityLabel: "Levels"),
            .init(kind: .filter, key: "s", label: "Sources", value: "All sources", actionID: "open_subsystems", accessibilityLabel: "Sources"),
            .init(kind: .filter, key: "/", label: "Search", value: empty ? "ownership" : "", actionID: "open_query", accessibilityLabel: "Search messages"),
        ]
        if empty {
            controls.append(.init(kind: .toolbar, key: "r", label: "Reset filters", actionID: "reset_filters", accessibilityLabel: "Reset filters"))
        }
        controls.append(.init(
            kind: .toolbar, key: "G", label: narrow ? "Latest" : "Following", actionID: "follow_latest",
            accessibilityLabel: narrow ? "Jump to latest output" : "Following the latest output",
            flags: narrow ? [.active] : []
        ))
        controls.append(.init(kind: .toolbar, key: "q", label: "Close", actionID: "close", accessibilityLabel: "Close \(title)"))
        let height: CGFloat = 250
        var flags: Wire.StructuredListFlags = [.resizable, .selectableText]
        if !narrow { flags.insert(.follow) }
        if empty { flags.insert(.filtersChanged) }
        state.update(Wire.StructuredList(
            surface: .output, offer: 1, focused: true, flags: flags, heightPercent: 50,
            selectedID: rows.last?.id ?? 0, currentID: 0,
            anchorID: narrow ? rows.first?.id ?? 0 : 0, title: title,
            hints: [], controls: controls, empty: nil, rows: rows
        ))
        return StructuredListView(state: state, sendAction: { _ in }, availableHeight: height * 2)
            .frame(width: narrow ? 180 : 800, height: height)
            .background(theme.editorBg)
            .environment(\.themeColors, theme)
    }

    static func extensionsDrawerPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = StructuredListState(surface: .snapshotDrawer)
        let controls: [Wire.StructuredListControl] = [
            .init(kind: .filter, label: "All (6)", actionID: "filter_all", accessibilityLabel: "Show all extensions", flags: [.active]),
            .init(kind: .filter, label: "Installing (2)", actionID: "filter_installing", accessibilityLabel: "Show installing extensions"),
            .init(kind: .filter, label: "Failed (1)", actionID: "filter_failed", accessibilityLabel: "Show failed extensions"),
            .init(kind: .toolbar, key: "o", label: "output", actionID: "output", accessibilityLabel: "Show install output"),
            .init(kind: .toolbar, key: "r", label: "retry", actionID: "retry", accessibilityLabel: "Retry failed install"),
            .init(kind: .toolbar, key: "e", label: "config", actionID: "config", accessibilityLabel: "Open config"),
            .init(kind: .toolbar, key: "q", label: "close", actionID: "close", accessibilityLabel: "Close Extensions"),
        ]
        let rows: [Wire.StructuredListRow] = [
            .init(id: 1, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Installing"),
            .init(id: 2, glyph: .working, tone: .muted, title: "minga_org", subtitle: "hex · minga_org ~> 0.4", meta: "Compiling", actions: [
                .init(kind: .rowAction, label: "Output", actionID: "output", accessibilityLabel: "Output minga_org"),
            ]),
            .init(id: 4, glyph: .waiting, tone: .muted, title: "minga_tools", subtitle: "git · github.com/getminga/minga_tools", meta: "Waiting", actions: [
                .init(kind: .rowAction, label: "Output", actionID: "output", accessibilityLabel: "Output minga_tools"),
            ]),
            .init(id: 5, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Failed"),
            .init(id: 6, glyph: .failed, tone: .error, flags: [.edgeMark], title: "minga_knowledge_graph", subtitle: "repo.hex.pm did not answer (attempt 2)", meta: "Failed", actions: [
                .init(kind: .rowAction, label: "Retry", actionID: "retry_extension", accessibilityLabel: "Retry minga_knowledge_graph"),
                .init(kind: .rowAction, label: "Output", actionID: "output", accessibilityLabel: "Output minga_knowledge_graph"),
            ]),
            .init(id: 7, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Installed"),
            .init(id: 8, glyph: .done, tone: .success, title: "minga_git_extended", subtitle: "running · hex · minga_git_extended", meta: "v0.4.2", actions: [
                .init(kind: .rowAction, label: "Config", actionID: "config", accessibilityLabel: "Config minga_git_extended"),
            ]),
            .init(id: 10, glyph: .done, tone: .success, title: "minga_snippets", subtitle: "running · hex · minga_snippets", meta: "v0.2.1", actions: [
                .init(kind: .rowAction, label: "Config", actionID: "config", accessibilityLabel: "Config minga_snippets"),
            ]),
            .init(id: 12, glyph: .done, tone: .success, title: "minga_mcp", subtitle: "running · built-in", meta: "v0.1.0", actions: [
                .init(kind: .rowAction, label: "Config", actionID: "config", accessibilityLabel: "Config minga_mcp"),
            ]),
        ]
        state.update(Wire.StructuredList(
            surface: .snapshotDrawer, offer: 1, focused: true, flags: [.selectionOnlyWhenFocused],
            status: .error, statusLabel: "1 failed", heightPercent: 0,
            selectedID: 2, currentID: 0,
            title: "Extensions", subtitle: "◌ 2 installing · ◆ 1 failed",
            hints: [], controls: controls, empty: nil, rows: rows
        ))
        return VStack(spacing: 0) {
            Spacer()
            StructuredListView(state: state, sendAction: { _ in }, availableHeight: 840)
        }
        .frame(width: 960, height: 340)
        .background(theme.roleColor(.surface))
        .environment(\.themeColors, theme)
    }

    static func toolsDrawerPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = StructuredListState(surface: .snapshotDrawer)
        let controls: [Wire.StructuredListControl] = [
            .init(kind: .filter, label: "All (6)", actionID: "filter_all", accessibilityLabel: "Show all tools", flags: [.active]),
            .init(kind: .filter, label: "Installing (1)", actionID: "filter_installing", accessibilityLabel: "Show installing tools"),
            .init(kind: .filter, label: "Updates (1)", actionID: "filter_updates", accessibilityLabel: "Show tools with updates"),
            .init(kind: .filter, label: "Installed (3)", actionID: "filter_installed", accessibilityLabel: "Show installed tools"),
            .init(kind: .filter, key: "/", label: "Filter tools...", actionID: "set_query", accessibilityLabel: "Filter tools"),
            .init(kind: .toolbar, key: "u", label: "Check updates", actionID: "check_updates", accessibilityLabel: "Check for tool updates"),
            .init(kind: .toolbar, key: "q", label: "close", actionID: "close", accessibilityLabel: "Close Tools"),
        ]
        let rows: [Wire.StructuredListRow] = [
            .init(id: 1, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Installing"),
            .init(id: 2, glyph: .working, tone: .muted, title: "expert", subtitle: "elixir · Official Elixir LSP · 11s elapsed", meta: "Compiling", actions: [
                .init(kind: .rowAction, label: "Output", actionID: "show_output", accessibilityLabel: "Output expert"),
            ]),
            .init(id: 3, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Update Available"),
            .init(id: 4, glyph: .warning, tone: .warning, title: "rust-analyzer", subtitle: "rust · Rust Language Server", meta: "v2026-12-14 → v2026-12-21", actions: [
                .init(kind: .rowAction, label: "Update", actionID: "update_tool", accessibilityLabel: "Update rust-analyzer"),
                .init(kind: .rowAction, label: "Uninstall", actionID: "uninstall_tool", accessibilityLabel: "Uninstall rust-analyzer"),
            ]),
            .init(id: 5, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Failed"),
            .init(id: 6, glyph: .failed, tone: .error, flags: [.edgeMark], title: "swiftlint", subtitle: "swift · checksum mismatch while extracting archive", meta: "Failed", actions: [
                .init(kind: .rowAction, label: "Retry", actionID: "retry_tool", accessibilityLabel: "Retry swiftlint"),
                .init(kind: .rowAction, label: "Output", actionID: "show_output", accessibilityLabel: "Output swiftlint"),
            ]),
            .init(id: 7, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Installed"),
            .init(id: 8, glyph: .done, tone: .success, title: "elixir-ls", subtitle: "elixir · Elixir Language Server", meta: "v0.24.1", actions: [
                .init(kind: .rowAction, label: "Uninstall", actionID: "uninstall_tool", accessibilityLabel: "Uninstall elixir-ls"),
            ]),
            .init(id: 10, glyph: .done, tone: .success, title: "prettier", subtitle: "js, ts, css · Code formatter", meta: "v3.4.2", actions: [
                .init(kind: .rowAction, label: "Uninstall", actionID: "uninstall_tool", accessibilityLabel: "Uninstall prettier"),
            ]),
            .init(id: 11, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Available"),
            .init(id: 12, glyph: .hint, tone: .muted, title: "stylua", subtitle: "lua · Opinionated Lua code formatter", meta: "available", actions: [
                .init(kind: .rowAction, label: "Install", actionID: "install_tool", accessibilityLabel: "Install stylua"),
            ]),
        ]
        state.update(Wire.StructuredList(
            surface: .snapshotDrawer, offer: 1, focused: true, flags: [.selectionOnlyWhenFocused],
            status: .error, statusLabel: "1 failed", heightPercent: 0,
            selectedID: 2, currentID: 0,
            title: "Tools", subtitle: "◌ 1 installing · ↑ 1 update · ◆ 1 failed",
            hints: [], controls: controls, empty: nil, rows: rows
        ))
        return VStack(spacing: 0) {
            Spacer()
            StructuredListView(state: state, sendAction: { _ in }, availableHeight: 840)
        }
        .frame(width: 960, height: 340)
        .background(theme.roleColor(.surface))
        .environment(\.themeColors, theme)
    }

    static func mcpSetupDrawerPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = StructuredListState(surface: .snapshotDrawer)
        let controls: [Wire.StructuredListControl] = [
            .init(kind: .filter, label: "All (7)", actionID: "filter_all", accessibilityLabel: "Show all MCP harnesses", flags: [.active]),
            .init(kind: .filter, label: "Detected (4)", actionID: "filter_detected", accessibilityLabel: "Show detected MCP harnesses"),
            .init(kind: .filter, label: "Connected (1)", actionID: "filter_connected", accessibilityLabel: "Show connected MCP harnesses"),
            .init(kind: .filter, key: "/", label: "Filter harnesses...", actionID: "set_query", accessibilityLabel: "Filter MCP harnesses"),
            .init(kind: .toolbar, key: "A", label: "Connect all", actionID: "connect_all", accessibilityLabel: "Connect all detected MCP harnesses"),
            .init(kind: .toolbar, key: "r", label: "Refresh", actionID: "refresh_mcp", accessibilityLabel: "Refresh MCP harnesses"),
            .init(kind: .toolbar, key: "q", label: "close", actionID: "close", accessibilityLabel: "Close MCP Setup"),
        ]
        let rows: [Wire.StructuredListRow] = [
            .init(id: 1, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Detected"),
            .init(id: 2, glyph: .waiting, tone: .muted, title: "Claude Code", subtitle: "~/.claude.json (claude mcp add --scope user minga -- minga mcp)", meta: "user", actions: [
                .init(kind: .rowAction, label: "Connect", actionID: "connect_harness", accessibilityLabel: "Connect Claude Code"),
            ]),
            .init(id: 4, glyph: .failed, tone: .error, flags: [.edgeMark], title: "Codex", subtitle: "CLI missing · ~/.codex/config.toml", meta: "user", actions: [
                .init(kind: .rowAction, label: "Connect", actionID: "connect_harness", accessibilityLabel: "Connect Codex"),
            ]),
            .init(id: 6, glyph: .done, tone: .success, title: "omp", subtitle: "~/.omp/agent/mcp.json", meta: "user", actions: [
                .init(kind: .rowAction, label: "Reconnect", actionID: "connect_harness", accessibilityLabel: "Reconnect omp"),
            ]),
            .init(id: 8, glyph: .waiting, tone: .muted, title: "Antigravity", subtitle: "~/.gemini/antigravity/mcp_config.json", meta: "user", actions: [
                .init(kind: .rowAction, label: "Connect", actionID: "connect_harness", accessibilityLabel: "Connect Antigravity"),
            ]),
            .init(id: 9, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Other"),
            .init(id: 10, glyph: .waiting, tone: .muted, title: "pi", subtitle: "~/.pi/agent/mcp.json", meta: "user", actions: [
                .init(kind: .rowAction, label: "Connect", actionID: "connect_harness", accessibilityLabel: "Connect pi"),
            ]),
            .init(id: 12, glyph: .waiting, tone: .muted, title: "Cursor", subtitle: "~/.cursor/mcp.json", meta: "user", actions: [
                .init(kind: .rowAction, label: "Connect", actionID: "connect_harness", accessibilityLabel: "Connect Cursor"),
            ]),
            .init(id: 14, glyph: .waiting, tone: .muted, title: ".mcp.json", subtitle: ".mcp.json", meta: "project", actions: [
                .init(kind: .rowAction, label: "Connect", actionID: "connect_harness", accessibilityLabel: "Connect .mcp.json"),
            ]),
        ]
        state.update(Wire.StructuredList(
            surface: .snapshotDrawer, offer: 1, focused: true, flags: [.selectionOnlyWhenFocused],
            status: .error, statusLabel: "1 failed", heightPercent: 0,
            selectedID: 2, currentID: 0,
            title: "MCP Setup", subtitle: "1 connected · 2 ready to connect · ◆ 1 failed",
            hints: [], controls: controls, empty: nil, rows: rows
        ))
        return VStack(spacing: 0) {
            Spacer()
            StructuredListView(state: state, sendAction: { _ in }, availableHeight: 840)
        }
        .frame(width: 960, height: 360)
        .background(theme.roleColor(.surface))
        .environment(\.themeColors, theme)
    }

    static func hostsDrawerPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = StructuredListState(surface: .snapshotDrawer)
        let controls: [Wire.StructuredListControl] = [
            .init(kind: .filter, label: "All (3)", actionID: "filter_all", accessibilityLabel: "Show all remote hosts", flags: [.active]),
            .init(kind: .filter, label: "Upgrade Required (2)", actionID: "filter_upgrade_required", accessibilityLabel: "Show remote hosts requiring upgrades"),
            .init(kind: .filter, label: "Connected (1)", actionID: "filter_connected", accessibilityLabel: "Show connected remote hosts"),
            .init(kind: .filter, key: "/", label: "Filter hosts...", actionID: "set_query", accessibilityLabel: "Filter remote hosts"),
            .init(kind: .toolbar, key: "r", label: "Refresh", actionID: "refresh_hosts", accessibilityLabel: "Refresh remote hosts"),
            .init(kind: .toolbar, key: "q", label: "close", actionID: "close", accessibilityLabel: "Close Hosts"),
        ]
        let rows: [Wire.StructuredListRow] = [
            .init(id: 1, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Upgrade Required"),
            .init(id: 2, glyph: .failed, tone: .error, flags: [.edgeMark], title: "basement", subtitle: "minga_server@100.64.0.12 · 0.4.0 → 0.5.0", meta: "upgrade required", actions: [
                .init(kind: .rowAction, label: "Upgrade", actionID: "upgrade_host", accessibilityLabel: "Upgrade basement"),
            ]),
            .init(id: 4, glyph: .warning, tone: .warning, flags: [.edgeMark], title: "devbox", subtitle: "minga_server@100.64.0.18 · 0.4.2 → 0.5.0 · 1 task · pkg", meta: "update available", actions: [
                .init(kind: .rowAction, label: "Copy cmd", actionID: "copy_upgrade_cmd", accessibilityLabel: "Copy cmd devbox"),
                .init(kind: .rowAction, label: "Messages", actionID: "open_messages", accessibilityLabel: "Messages devbox"),
                .init(kind: .rowAction, label: "Start Agent", actionID: "start_agent", accessibilityLabel: "Start Agent devbox"),
            ]),
            .init(id: 5, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Connected"),
            .init(id: 6, glyph: .done, tone: .success, title: "studio", subtitle: "minga_server@100.64.0.24 · 0.5.0 · 2 tasks", meta: "connected", actions: [
                .init(kind: .rowAction, label: "Messages", actionID: "open_messages", accessibilityLabel: "Messages studio"),
                .init(kind: .rowAction, label: "Start Agent", actionID: "start_agent", accessibilityLabel: "Start Agent studio"),
            ]),
        ]
        state.update(Wire.StructuredList(
            surface: .snapshotDrawer, offer: 1, focused: true, flags: [.selectionOnlyWhenFocused],
            status: .error, statusLabel: "2 upgrade required", heightPercent: 0,
            selectedID: 2, currentID: 0,
            title: "Hosts", subtitle: "2 upgrade required · 1 connected",
            hints: [], controls: controls, empty: nil, rows: rows
        ))
        return VStack(spacing: 0) {
            Spacer()
            StructuredListView(state: state, sendAction: { _ in }, availableHeight: 840)
        }
        .frame(width: 960, height: 320)
        .background(theme.roleColor(.surface))
        .environment(\.themeColors, theme)
    }

    static func projectTrustDrawerPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = StructuredListState(surface: .snapshotDrawer)
        let controls: [Wire.StructuredListControl] = [
            .init(kind: .toolbar, key: "t", label: "Trust project", actionID: "trust_project", accessibilityLabel: "Trust project", tone: .accent),
            .init(kind: .toolbar, key: "q", label: "close", actionID: "close", accessibilityLabel: "Close Project Trust"),
        ]
        let rows: [Wire.StructuredListRow] = [
            .init(id: 1, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Project Config"),
            .init(id: 2, glyph: .waiting, tone: .warning, flags: [.edgeMark, .actionable], title: ".minga.exs", subtitle: "Elixir project config (1 extension)", meta: "pending trust"),
            .init(id: 3, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "MCP Servers"),
            .init(id: 4, glyph: .waiting, tone: .warning, flags: [.edgeMark, .actionable], title: "github", subtitle: "npx @modelcontextprotocol/server-github (cwd: acme-api, env: GITHUB_TOKEN)", meta: "pending trust"),
            .init(id: 5, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Plugins"),
            .init(id: 6, glyph: .waiting, tone: .warning, flags: [.edgeMark, .actionable], title: "acme_tools", subtitle: ".minga/plugins/acme_tools", meta: "pending trust"),
            .init(id: 7, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Agent Instructions"),
            .init(id: 8, glyph: .waiting, tone: .warning, flags: [.edgeMark, .actionable], title: "AGENTS.md", subtitle: "Agent instructions (1842 bytes)", meta: "pending trust"),
            .init(id: 9, glyph: .none, tone: .muted, flags: [.sectionHeader], title: "Agent Skills"),
            .init(id: 10, glyph: .waiting, tone: .warning, flags: [.edgeMark, .actionable], title: ".agents/skills/deploy", subtitle: "Agent skill", meta: "pending trust"),
        ]
        let banner = Wire.StructuredListBanner(
            id: 1,
            tone: .warning,
            message: "Nothing project-local runs or loads until you trust this project.",
            actionID: "trust_project",
            actionLabel: "Trust project"
        )
        state.update(Wire.StructuredList(
            surface: .snapshotDrawer, offer: 1, focused: true, flags: [.selectionOnlyWhenFocused],
            status: .waiting, statusLabel: "", heightPercent: 0,
            selectedID: 2, currentID: 0,
            title: "Project Trust", subtitle: "~/code/acme-api · Untrusted (5 items)",
            hints: [],
            controls: controls, banner: banner, empty: nil, rows: rows
        ))
        return VStack(spacing: 0) {
            Spacer()
            StructuredListView(state: state, sendAction: { _ in }, availableHeight: 840)
        }
        .frame(width: 960, height: 420)
        .background(theme.roleColor(.surface))
        .environment(\.themeColors, theme)
    }

    // MARK: - SettingsView

    static func settingsPreview() -> some View {
        let appState = AppState()
        let encoder = PreviewFixtures.encoder()
        appState.encoder = encoder
        appState.gui.settingsState.sendAction = FrontendActionComposition.settingsStateHandler(encoder: encoder)

        // Populate settings state to skip the loading spinner
        let settings = appState.gui.settingsState
        settings.isLoading = false
        settings.currentThemeName = "doom_one"
        settings.fontFamily = "Menlo"
        settings.fontSize = 13
        settings.fontWeight = "regular"
        settings.fontLigatures = true
        settings.tabWidth = 2
        settings.lineNumbers = .absolute
        settings.wordWrap = false
        settings.cursorBlink = true
        settings.cursorline = true
        settings.themePreviews = [
            Wire.ThemePreview(name: "Doom One", atom: "doom_one", editorBg: 0x282C34, editorFg: 0xBBC2CF, accent: 0x51AFEF),
            Wire.ThemePreview(name: "Tokyo Night", atom: "tokyo_night", editorBg: 0x1A1B26, editorFg: 0xC0CAF5, accent: 0x7AA2F7),
            Wire.ThemePreview(name: "Catppuccin Mocha", atom: "catppuccin_mocha", editorBg: 0x1E1E2E, editorFg: 0xCDD6F4, accent: 0x89B4FA),
            Wire.ThemePreview(name: "Solarized Dark", atom: "solarized_dark", editorBg: 0x002B36, editorFg: 0x839496, accent: 0x268BD2),
            Wire.ThemePreview(name: "Gruvbox Dark", atom: "gruvbox_dark", editorBg: 0x282828, editorFg: 0xEBDBB2, accent: 0xFE8019),
            Wire.ThemePreview(name: "Nord", atom: "nord", editorBg: 0x2E3440, editorFg: 0xD8DEE9, accent: 0x88C0D0),
        ]

        return SettingsView(
            state: appState.gui.settingsState,
            sendAction: FrontendActionComposition.settingsHandler(encoder: appState.encoder)
        )
            .frame(width: 600, height: 480)
            .environment(\.themeColors, appState.gui.themeColors)
    }


    // MARK: - ObservatoryView

    static func observatoryPreview() -> some View {
        let state = StructuredListState(surface: .observatory)
        let theme = PreviewFixtures.theme()
        let inspectAction = Wire.StructuredListControl(kind: .rowAction, label: "info.circle", actionID: "inspect", accessibilityLabel: "Inspect")
        let rows: [Wire.StructuredListRow] = [
            Wire.StructuredListRow(id: 1, parentID: 0, depth: 0, glyph: .supervisor, tone: .success, flags: [.actionable, .expandable, .expanded], title: "Minga.Application", subtitle: "Supervisor · <0.100.0>", badge: "180.0 KB", samples: [0.12, 0.18, 0.13, 0.22, 0.19, 0.24], actions: [inspectAction]),
            Wire.StructuredListRow(id: 2, parentID: 1, depth: 1, glyph: .supervisor, tone: .success, flags: [.actionable, .expandable, .expanded], title: "Minga.Foundation.Supervisor", subtitle: "Supervisor · <0.101.0>", badge: "94.2 KB", samples: [0.10, 0.12, 0.09, 0.11, 0.10, 0.13], actions: [inspectAction]),
            Wire.StructuredListRow(id: 3, parentID: 2, depth: 2, glyph: .service, tone: .warning, flags: [.actionable], title: "Minga.Events", subtitle: "Service · <0.102.0>", badge: "57.5 KB", samples: [0.08, 0.20, 0.12, 0.18, 0.16, 0.19], actions: [inspectAction]),
            Wire.StructuredListRow(id: 4, parentID: 1, depth: 1, glyph: .supervisor, tone: .success, flags: [.actionable, .expandable, .expanded], title: "Minga.Editor.Supervisor", subtitle: "Supervisor · <0.120.0>", badge: "120.0 KB", samples: [0.18, 0.16, 0.20, 0.21, 0.19, 0.24], actions: [inspectAction]),
            Wire.StructuredListRow(id: 5, parentID: 4, depth: 2, glyph: .worker, tone: .warning, flags: [.actionable], title: "MingaEditor", subtitle: "Worker · <0.121.0>", badge: "209.0 KB", samples: [0.24, 0.42, 0.32, 0.54, 0.37, 0.49], actions: [inspectAction]),
            Wire.StructuredListRow(id: 6, parentID: 4, depth: 2, glyph: .buffer, tone: .success, flags: [.actionable], title: "Minga.Buffer.Process", subtitle: "Buffer · <0.122.0>", badge: "72.0 KB", samples: [0.10, 0.14, 0.11, 0.15, 0.12, 0.16], actions: [inspectAction]),
            Wire.StructuredListRow(id: 7, parentID: 1, depth: 1, glyph: .agentSession, tone: .error, flags: [.actionable], title: "MingaAgent.SessionManager", subtitle: "Agent · <0.130.0>", badge: "301.0 KB", samples: [0.38, 0.48, 0.62, 0.57, 0.72, 0.66], actions: [inspectAction]),
            Wire.StructuredListRow(id: 8, parentID: 1, depth: 1, glyph: .lsp, tone: .warning, flags: [.actionable], title: "Minga.LSP.Client", subtitle: "LSP · <0.140.0>", badge: "152.0 KB", samples: [0.16, 0.18, 0.26, 0.22, 0.28, 0.24], actions: [inspectAction]),
        ]
        state.update(Wire.StructuredList(
            surface: .observatory,
            placement: Wire.StructuredListPlacement.sidebar.rawValue,
            offer: 1,
            focused: true,
            flags: [],
            status: .ready,
            statusLabel: "8",
            selectedID: 0,
            currentID: 0,
            title: "BEAM Observatory",
            subtitle: "1.2 MB",
            hints: [Wire.StructuredListHint(key: "q", label: "close", actionID: "close", accessibilityLabel: "Close BEAM Observatory")],
            empty: nil,
            rows: rows
        ))

        return StructuredListView(state: state, sendAction: { _ in }, availableHeight: 640)
            .frame(width: 320, height: 640)
            .background(theme.treeBg)
            .environment(theme)
    }

}
