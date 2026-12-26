/// Reusable preview fixture data builders for PreviewRegistry and #Preview macros.

import SwiftUI
import MingaProtocol

// MARK: - .mingaChrome PreviewModifier (AC #7)

/// A `PreviewModifier` that injects the standard Doom One preview theme into any
/// `#Preview` block. Usage: `#Preview("Foo", traits: .mingaChrome) { FooView(...) }`.
///
/// `Context = Void` keeps `makeSharedContext()` nonisolated async-safe — no
/// `@MainActor` call occurs there. Theme setup defers to `onAppear` inside
/// `_MingaChromeHost`, which runs on the main actor where `ThemeColors` lives.
public struct MingaChromeModifier: PreviewModifier {
    public typealias Context = Void

    public static func makeSharedContext() async throws {}

    public func body(content: Content, context: Void) -> some View {
        _MingaChromeHost(content: content)
    }
}

/// Internal helper view that holds the preview theme in `@State` so the theme
/// is populated on first appear rather than at struct-init time (avoiding the
/// nonisolated-context restriction on `@MainActor` code).
private struct _MingaChromeHost<Content: View>: View {
    @State private var theme: ThemeColors?
    let content: Content

    var body: some View {
        let t = theme ?? ThemeColors()
        content
            .environment(\.themeColors, t)
            .background(t.editorBg)
            .onAppear {
                if theme == nil {
                    theme = PreviewFixtures.theme()
                }
            }
    }
}

public extension PreviewTrait where T == Preview.ViewTraits {
    /// Applies the standard Doom One preview theme and editor background so individual
    /// `#Preview` blocks do not need to repeat `.environment(\.themeColors, theme)` boilerplate.
    static var mingaChrome: PreviewTrait<T> {
        .modifier(MingaChromeModifier())
    }
}

public enum PreviewFixtures {

    /// Vim mode used for preview fixture state.
    public enum PreviewMode {
        case normal
        case insert
    }

    // MARK: - Theme & Encoder

    /// Preview-only theme fixture. Runtime theme selection comes from the BEAM through the gui_theme the shared Rust core commits; previews apply explicit slots because ThemeColors itself starts with neutral bootstrap colors.
    public static func theme() -> ThemeColors {
        let theme = ThemeColors()
        applyPreviewTheme(to: theme)
        return theme
    }

    /// Doom One's GUI palette, including agent chrome. Keep this fixture aligned
    /// with `lib/minga_editor/ui/theme/doom_one.ex` and the GUI theme encoder.
    public static var themeSlots: [(UInt8, UInt8, UInt8, UInt8)] {
        let colors: [UInt8: UInt32] = [
            GUI_COLOR_EDITOR_BG: 0x282C34, GUI_COLOR_EDITOR_FG: 0xBBC2CF,
            GUI_COLOR_TREE_BG: 0x23272E, GUI_COLOR_TREE_FG: 0xBBC2CF,
            GUI_COLOR_TREE_SELECTION_BG: 0x3E4451, GUI_COLOR_TREE_SELECTION_FG: 0xBBC2CF,
            GUI_COLOR_TREE_DIR_FG: 0xBBC2CF, GUI_COLOR_TREE_ACTIVE_FG: 0x98BE65,
            GUI_COLOR_TREE_HEADER_BG: 0x23272E, GUI_COLOR_TREE_HEADER_FG: 0x51AFEF,
            GUI_COLOR_TREE_SEPARATOR_FG: 0x5B6268, GUI_COLOR_TREE_GUIDE_FG: 0x5B6268,
            GUI_COLOR_TREE_GIT_MODIFIED: 0xA9A1E1, GUI_COLOR_TREE_GIT_STAGED: 0x98BE65,
            GUI_COLOR_TREE_GIT_UNTRACKED: 0x3F444A,
            GUI_COLOR_TAB_BG: 0x23272E, GUI_COLOR_TAB_ACTIVE_BG: 0x282C34,
            GUI_COLOR_TAB_ACTIVE_FG: 0xBBC2CF, GUI_COLOR_TAB_INACTIVE_FG: 0x5B6268,
            GUI_COLOR_TAB_MODIFIED_FG: 0xDA8548, GUI_COLOR_TAB_SEPARATOR_FG: 0x3F444A,
            GUI_COLOR_TAB_CLOSE_HOVER_FG: 0xFF6C6B, GUI_COLOR_TAB_ATTENTION_FG: 0xFF6C6B,
            GUI_COLOR_POPUP_BG: 0x21242B, GUI_COLOR_POPUP_FG: 0xDFDFDF,
            GUI_COLOR_POPUP_BORDER: 0x73797E, GUI_COLOR_POPUP_SEL_BG: 0x2257A0,
            GUI_COLOR_POPUP_SEL_FG: 0xDFDFDF, GUI_COLOR_POPUP_KEY_FG: 0x46D9FF,
            GUI_COLOR_POPUP_GROUP_FG: 0x51AFEF, GUI_COLOR_POPUP_DESC_FG: 0xDFDFDF,
            GUI_COLOR_SURFACE_ALT: 0x23272E,
            GUI_COLOR_MODELINE_BAR_BG: 0x23272E, GUI_COLOR_MODELINE_BAR_FG: 0xBBC2CF,
            GUI_COLOR_MODELINE_INFO_BG: 0x3F444A, GUI_COLOR_MODELINE_INFO_FG: 0xBBC2CF,
            GUI_COLOR_MODE_NORMAL_BG: 0x51AFEF, GUI_COLOR_MODE_NORMAL_FG: 0x000000,
            GUI_COLOR_MODE_INSERT_BG: 0x98BE65, GUI_COLOR_MODE_INSERT_FG: 0x000000,
            GUI_COLOR_MODE_VISUAL_BG: 0xC678DD, GUI_COLOR_MODE_VISUAL_FG: 0x000000,
            GUI_COLOR_STATUSBAR_ACCENT_FG: 0x51AFEF, GUI_COLOR_ACCENT: 0x51AFEF,
            GUI_COLOR_GUTTER_FG: 0x5B6268, GUI_COLOR_GUTTER_CURRENT_FG: 0xBBC2CF,
            GUI_COLOR_GUTTER_ERROR_FG: 0xFF6C6B, GUI_COLOR_GUTTER_WARNING_FG: 0xECBE7B,
            GUI_COLOR_GUTTER_INFO_FG: 0x51AFEF, GUI_COLOR_GUTTER_HINT_FG: 0x5B6268,
            GUI_COLOR_GUTTER_FOLD_FG: 0x5B6268,
            GUI_COLOR_GIT_ADDED_FG: 0x98BE65, GUI_COLOR_GIT_MODIFIED_FG: 0xDA8548,
            GUI_COLOR_GIT_DELETED_FG: 0xFF6C6B,
            GUI_COLOR_HIGHLIGHT_READ_BG: 0x3A3F4B, GUI_COLOR_HIGHLIGHT_WRITE_BG: 0x4A3F2B,
            GUI_COLOR_SELECTION_BG: 0x264F78,
            GUI_COLOR_AGENT_STATUS_IDLE: 0x5B6268, GUI_COLOR_AGENT_STATUS_WORKING: 0x98BE65,
            GUI_COLOR_AGENT_STATUS_ITERATING: 0x98BE65, GUI_COLOR_AGENT_STATUS_NEEDS_YOU: 0xDA8548,
            GUI_COLOR_AGENT_STATUS_DONE: 0x98BE65, GUI_COLOR_AGENT_STATUS_ERRORED: 0xFF6C6B,
            GUI_COLOR_AGENT_PANEL_BG: 0x282C34, GUI_COLOR_AGENT_HEADER_BG: 0x1E2127,
            GUI_COLOR_AGENT_HEADER_FG: 0x51AFEF, GUI_COLOR_AGENT_USER_BORDER: 0x51AFEF,
            GUI_COLOR_AGENT_USER_LABEL: 0x51AFEF, GUI_COLOR_AGENT_ASSISTANT_BORDER: 0x98BE65,
            GUI_COLOR_AGENT_ASSISTANT_LABEL: 0x98BE65, GUI_COLOR_AGENT_INPUT_BORDER: 0x51AFEF,
            GUI_COLOR_AGENT_INPUT_BG: 0x282C34, GUI_COLOR_AGENT_INPUT_PLACEHOLDER: 0x5B6268,
            GUI_COLOR_AGENT_TEXT_FG: 0xBBC2CF, GUI_COLOR_AGENT_TOOL_BORDER: 0xECBE7B,
            GUI_COLOR_AGENT_TOOL_HEADER: 0xECBE7B, GUI_COLOR_AGENT_CODE_BG: 0x1E2127,
            GUI_COLOR_AGENT_CODE_BORDER: 0x5B6268,
        ]
        return colors.sorted { $0.key < $1.key }.map { slot, rgb in
            (slot, UInt8((rgb >> 16) & 0xFF), UInt8((rgb >> 8) & 0xFF), UInt8(rgb & 0xFF))
        }
    }

    /// Applies the complete Doom One fixture to the GUI state's owned theme.
    public static func applyPreviewTheme(to theme: ThemeColors) {
        theme.applySlots(themeSlots)
    }

    public static func encoder() -> OutboundActionEncoding {
        ClosureOutboundActionEncoder { _ in .accepted }
    }

    // MARK: - State Population Helpers

    public static func populateFileTree(_ state: FileTreeState) {
        state.update(
            version: 1,
            selectedId: "lib/minga/editor.ex",
            focused: true,
            treeWidth: 30,
            rootPath: "/Users/dev/code/minga",
            rawEntries: fileTreeRawEntries(),
            treeState: FileTreeVisibilityState.ready.rawValue
        )
    }

    public static func populateGitStatus(_ state: GitStatusState) {
        state.update(
            repoState: .normal,
            branchName: "feat/preview-host",
            ahead: 2,
            behind: 0,
            syncing: false,
            entries: gitStatusEntries(),
            toast: nil,
            entryBasePath: "/Users/dev/code/minga",
            lastCommitMessage: "feat(editor): add preview host target",
            stashCount: 1,
            panelID: 1,
            commitTargetID: 101
        )
        state.updateDraft("feat(macos): polish preview snapshots", for: state.snapshot.panelID)
    }

    /// Project home fixture matching what the BEAM builder emits for a project with recents and a task (#4056).
    public static func emptyStateReturningUser() -> [Wire.EmptyStateSection] {
        [
            Wire.EmptyStateSection(sectionId: 1, title: "Recent in this project", items: [
                Wire.EmptyStateItem(kind: 1, id: "recent-1", label: "chrome_state.ex", detail: "lib/minga_editor/session", jumpKey: "1", chord: "", icon: "\u{E62D}", iconColorRGB: 0xA074C4),
                Wire.EmptyStateItem(kind: 1, id: "recent-2", label: "retry.ex", detail: "lib/minga_agent", jumpKey: "2", chord: "", icon: "\u{E62D}", iconColorRGB: 0xA074C4),
                Wire.EmptyStateItem(kind: 1, id: "recent-3", label: "ContentView.swift", detail: "macos/Sources", jumpKey: "3", chord: "", icon: "\u{E755}", iconColorRGB: 0xF05138),
            ], empty: "Nothing opened here yet."),
            Wire.EmptyStateSection(sectionId: 5, title: "Minga agents", items: [
                Wire.EmptyStateItem(kind: 5, id: "task-3", label: "Add tests for the usage-limit classifier", detail: "Needs you", jumpKey: "", chord: "", icon: "", iconColorRGB: 0, state: "needs_you"),
                Wire.EmptyStateItem(kind: 5, id: "task-4", label: "Update the agent docs for the Spine", detail: "Done · 2 files to review", jumpKey: "", chord: "", icon: "", iconColorRGB: 0, state: "done"),
            ]),
            Wire.EmptyStateSection(sectionId: 6, title: "Next", items: [
                Wire.EmptyStateItem(kind: 2, id: "action-project_find_file", label: "Find a file", detail: "", jumpKey: "", chord: "SPC SPC", icon: "", iconColorRGB: 0),
                Wire.EmptyStateItem(kind: 2, id: "action-agent_new_task", label: "New background agent", detail: "", jumpKey: "", chord: "SPC a t", icon: "", iconColorRGB: 0),
                Wire.EmptyStateItem(kind: 2, id: "action-toggle_file_tree", label: "File tree", detail: "", jumpKey: "", chord: "SPC o p", icon: "", iconColorRGB: 0),
                Wire.EmptyStateItem(kind: 2, id: "action-project_switch", label: "Switch project", detail: "", jumpKey: "", chord: "SPC p p", icon: "", iconColorRGB: 0),
            ]),
        ]
    }

    /// Project home header for `emptyStateReturningUser()`.
    public static func emptyStateReturningUserHeader() -> Wire.EmptyStateHeader {
        Wire.EmptyStateHeader(title: "minga", path: "~/code/minga", status: "main · 11 changed")
    }

    /// Home outside any project: recent projects, numbered (#4056).
    public static func emptyStateFirstRun() -> [Wire.EmptyStateSection] {
        [
            Wire.EmptyStateSection(sectionId: 4, title: "Recent projects", items: [
                Wire.EmptyStateItem(kind: 4, id: "project-1", label: "minga", detail: "~/code/self/minga", jumpKey: "1", chord: "", icon: "", iconColorRGB: 0),
                Wire.EmptyStateItem(kind: 4, id: "project-2", label: "headsdown", detail: "~/code/work/headsdown", jumpKey: "2", chord: "", icon: "", iconColorRGB: 0),
            ], empty: "No projects yet."),
            Wire.EmptyStateSection(sectionId: 6, title: "Next", items: [
                Wire.EmptyStateItem(kind: 2, id: "action-project_switch", label: "Switch project", detail: "", jumpKey: "", chord: "SPC p p", icon: "", iconColorRGB: 0),
                Wire.EmptyStateItem(kind: 2, id: "action-find_file", label: "Find a file", detail: "", jumpKey: "", chord: "SPC f f", icon: "", iconColorRGB: 0),
                Wire.EmptyStateItem(kind: 2, id: "action-project_add", label: "Add a project", detail: "", jumpKey: "", chord: "SPC p a", icon: "", iconColorRGB: 0),
            ]),
        ]
    }

    /// Rich v3 Outside Home snapshot matching `Chrome_Home.dc.html`.
    public static func emptyStateOutsideSnapshot(focusedId: String = "project-1") -> EmptyStateSnapshot {
        EmptyStateSnapshot(
            place: EmptyStatePlace.outside.rawValue,
            title: "Minga",
            path: "~",
            focusedId: focusedId,
            composerFocused: false,
            composerText: "",
            composerTargetLabel: "Scratch",
            composerIsScratch: true,
            composerPlaceholder: "Ask Minga anything, explore an idea, or start a Scratch task…",
            composerFocusHint: "i",
            modelLabel: "Sonnet 5",
            thinkingLabel: "Low",
            providerStatus: EmptyStateProviderStatus.connected.rawValue,
            sections: [
                EmptyStateSectionModel(sectionId: EmptyStateSectionKind.next.rawValue, title: "Next", items: [
                    EmptyStateItemModel(kind: EmptyStateItemKind.action.rawValue, itemId: "action-project_new", label: "New project", detail: "", jumpKey: "", chord: "SPC p n", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.add.rawValue),
                    EmptyStateItemModel(kind: EmptyStateItemKind.action.rawValue, itemId: "action-project_switch", label: "Switch project", detail: "", jumpKey: "", chord: "SPC p p", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.switchProject.rawValue),
                    EmptyStateItemModel(kind: EmptyStateItemKind.action.rawValue, itemId: "action-find_file", label: "Find a file", detail: "", jumpKey: "", chord: "SPC f f", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.search.rawValue),
                ]),
                EmptyStateSectionModel(sectionId: EmptyStateSectionKind.projects.rawValue, title: "Recent projects", items: [
                    EmptyStateItemModel(kind: EmptyStateItemKind.project.rawValue, itemId: "project-1", label: "minga", detail: "~/code/minga", jumpKey: "1", chord: "", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.project.rawValue, needsYouCount: 1, workingCount: 1, branch: "main", changedCount: 11, openFilesCount: 3, recencyLabel: "today"),
                    EmptyStateItemModel(kind: EmptyStateItemKind.project.rawValue, itemId: "project-2", label: "acme-api", detail: "~/code/acme-api", jumpKey: "2", chord: "", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.project.rawValue, branch: "feat/queue-sync", changedCount: 4, openFilesCount: 2, recencyLabel: "yesterday"),
                    EmptyStateItemModel(kind: EmptyStateItemKind.project.rawValue, itemId: "project-3", label: "notes", detail: "~/Documents/notes", jumpKey: "3", chord: "", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.project.rawValue, flags: EmptyStateItemFlags.unsavedRecovery.rawValue, recencyLabel: "last week"),
                ], empty: "No projects opened yet. Create or switch to a project above."),
                EmptyStateSectionModel(sectionId: EmptyStateSectionKind.recentChats.rawValue, title: "Recent chats", items: [
                    EmptyStateItemModel(kind: EmptyStateItemKind.recentChat.rawValue, itemId: "task-1", label: "Add tests for the usage-limit classifier", detail: "", jumpKey: "4", chord: "", icon: "", iconColor: nil, state: "needs_you", iconKind: EmptyStateIconKind.chat.rawValue, stateCode: EmptyStateItemStateCode.needsYou.rawValue, group: EmptyStateChatGroup.active.rawValue, recencyLabel: "2m", targetLabel: "minga", snippet: "Approval pending: create test/minga_agent/usage_limit_test.exs (+86)"),
                    EmptyStateItemModel(kind: EmptyStateItemKind.recentChat.rawValue, itemId: "task-2", label: "Draft a CLI for parsing CSV billing exports", detail: "", jumpKey: "5", chord: "", icon: "", iconColor: nil, state: "working", iconKind: EmptyStateIconKind.chat.rawValue, stateCode: EmptyStateItemStateCode.working.rawValue, group: EmptyStateChatGroup.active.rawValue, flags: EmptyStateItemFlags.isScratch.rawValue, recencyLabel: "now", targetLabel: "Scratch", snippet: "Running mix test on scratch/billing_parser_test.exs · step 2 of 4"),
                    EmptyStateItemModel(kind: EmptyStateItemKind.recentChat.rawValue, itemId: "task-3", label: "Update the agent docs for the Spine", detail: "", jumpKey: "6", chord: "", icon: "", iconColor: nil, meta: "2 to review", state: "done", iconKind: EmptyStateIconKind.chat.rawValue, stateCode: EmptyStateItemStateCode.done.rawValue, group: EmptyStateChatGroup.active.rawValue, recencyLabel: "12m", targetLabel: "minga", snippet: "2 files ready to review · docs/design/surfaces.md, anatomy.md"),
                    EmptyStateItemModel(kind: EmptyStateItemKind.recentChat.rawValue, itemId: "task-4", label: "Compare SQLite WAL checkpoint tradeoffs", detail: "", jumpKey: "7", chord: "", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.chat.rawValue, group: EmptyStateChatGroup.earlier.rawValue, flags: EmptyStateItemFlags.isScratch.rawValue, recencyLabel: "2h", targetLabel: "Scratch", snippet: "Summarized passive vs. truncate modes for SessionStore durability"),
                    EmptyStateItemModel(kind: EmptyStateItemKind.action.rawValue, itemId: "action-agent_session_history", label: "All sessions", detail: "", jumpKey: "", chord: "SPC '", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.sessions.rawValue),
                ], empty: "No conversations yet. Type a prompt to start in Scratch.", activeCount: 2),
            ]
        )
    }

    /// Rich v3 Project Home snapshot matching `Chrome_Home.dc.html`.
    public static func emptyStateProjectSnapshot(focusedId: String = "recent-1") -> EmptyStateSnapshot {
        EmptyStateSnapshot(
            place: EmptyStatePlace.project.rawValue,
            title: "minga",
            path: "~/code/minga",
            projectIcon: "minga",
            gitBranch: "main",
            gitChangedCount: 11,
            lastCommitAge: "2 h ago",
            reviewLabel: "Review 2 files",
            reviewShortcut: "SPC a r",
            focusedId: focusedId,
            composerFocused: false,
            composerText: "",
            composerTargetLabel: "minga",
            composerIsScratch: false,
            composerPlaceholder: "Ask Minga about minga, plan a refactor, or fix a bug…",
            composerFocusHint: "i",
            modelLabel: "Sonnet 5",
            thinkingLabel: "Low",
            providerStatus: EmptyStateProviderStatus.connected.rawValue,
            sections: [
                EmptyStateSectionModel(sectionId: EmptyStateSectionKind.next.rawValue, title: "Next", items: [
                    EmptyStateItemModel(kind: EmptyStateItemKind.action.rawValue, itemId: "action-project_find_file", label: "Find a file", detail: "", jumpKey: "", chord: "SPC SPC", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.search.rawValue),
                    EmptyStateItemModel(kind: EmptyStateItemKind.action.rawValue, itemId: "action-toggle_file_tree", label: "File tree", detail: "", jumpKey: "", chord: "SPC o p", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.tree.rawValue),
                    EmptyStateItemModel(kind: EmptyStateItemKind.action.rawValue, itemId: "action-git_status", label: "Git status", detail: "", jumpKey: "", chord: "SPC g g", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.git.rawValue),
                    EmptyStateItemModel(kind: EmptyStateItemKind.action.rawValue, itemId: "action-project_switch", label: "Switch project", detail: "", jumpKey: "", chord: "SPC p p", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.switchProject.rawValue),
                ]),
                EmptyStateSectionModel(sectionId: EmptyStateSectionKind.recent.rawValue, title: "Recent files", items: [
                    EmptyStateItemModel(kind: EmptyStateItemKind.recentFile.rawValue, itemId: "recent-1", label: "empty_state_builder.ex", detail: "lib/minga_editor/render_model/ui", jumpKey: "1", chord: "", icon: "\u{E62D}", iconColor: nil, iconKind: EmptyStateIconKind.file.rawValue, flags: EmptyStateItemFlags.pinned.rawValue | EmptyStateItemFlags.mingaEdit.rawValue, gitStatus: "M", lineHint: "Ln 142", dirPath: "lib/minga_editor/render_model/ui", filename: "empty_state_builder.ex", recencyLabel: "10m"),
                    EmptyStateItemModel(kind: EmptyStateItemKind.recentFile.rawValue, itemId: "recent-2", label: "EmptyStateView.swift", detail: "macos/Sources/Views/EditorChrome", jumpKey: "2", chord: "", icon: "\u{E755}", iconColor: nil, iconKind: EmptyStateIconKind.file.rawValue, gitStatus: "M", lineHint: "Ln 88", dirPath: "macos/Sources/Views/EditorChrome", filename: "EmptyStateView.swift", errorCount: 2, recencyLabel: "42m"),
                ], empty: "Nothing opened here yet."),
                EmptyStateSectionModel(sectionId: EmptyStateSectionKind.recentChats.rawValue, title: "Recent chats", items: [
                    EmptyStateItemModel(kind: EmptyStateItemKind.recentChat.rawValue, itemId: "task-1", label: "Add tests for the usage-limit classifier", detail: "", jumpKey: "3", chord: "", icon: "", iconColor: nil, state: "needs_you", iconKind: EmptyStateIconKind.chat.rawValue, stateCode: EmptyStateItemStateCode.needsYou.rawValue, group: EmptyStateChatGroup.active.rawValue, recencyLabel: "2m", targetLabel: "minga", snippet: "Approval pending: create test/minga_agent/usage_limit_test.exs (+86)"),
                    EmptyStateItemModel(kind: EmptyStateItemKind.action.rawValue, itemId: "action-agent_session_history", label: "All sessions", detail: "", jumpKey: "", chord: "SPC '", icon: "", iconColor: nil, iconKind: EmptyStateIconKind.sessions.rawValue),
                ], empty: "No conversations in this folder yet.", activeCount: 1),
            ]
        )
    }

    /// Valid-path `New project` modal snapshot matching `Chrome_Home_Dialog.dc.html`.
    public static func newProjectModalSnapshot() -> NewProjectModalSnapshot {
        NewProjectModalSnapshot(
            isExistingGit: false,
            submitting: false,
            canSubmit: true,
            title: "New project",
            pathText: "~/code/pulse-cli",
            resolvedPath: "~/code/pulse-cli",
            error: "",
            statusText: "",
            createHint: "",
            submitLabel: "Create project",
            submitKey: "↩",
            cancelLabel: "Cancel",
            cancelKey: "Esc",
            steps: ["1. mkdir -p", "2. git init", "3. Register and open Home"]
        )
    }

    public static func populateCompletion(_ state: CompletionState) {
        state.update(visible: true, anchorRow: 5, anchorCol: 10, selectedIndex: 1, rawItems: completionItems(), documentation: [])
    }

    public static func populateAgentChat(_ state: AgentChatState) {
        state.update(
            visible: true,
            status: .executingTool,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "Make the notification card use the configured theme",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 52,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.seed(messages: agentChatMessages())
    }

    /// The narrow Agent conversation fixture: no sidebar, and the All Changes row.
    public static func populateAgentWorkspace(_ gui: GUIState) {
        gui.sidebarHostState.update(activeId: "", sidebars: [])
        let rows: [Wire.StructuredListRow] = ["lib/minga/editor.ex", "macos/Sources/Views/NotificationCenterView.swift"].enumerated().map { index, path in
            Wire.StructuredListRow(
                id: UInt64(index + 1), tone: .muted, flags: [.actionable, .titleTruncateHead],
                title: path, subtitle: "Review", meta: "1 +12/-3"
            )
        }
        gui.editTimelineListState.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 1,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 0,
            title: "Edit Timeline",
            hints: [],
            controls: [Wire.StructuredListControl(kind: .toolbar, label: "All Changes", actionID: "browse_files", accessibilityLabel: "Search all Agent changed files", tone: .accent)],
            empty: nil,
            rows: rows
        ))
    }

    // MARK: - StatusBar Helpers

    public static func statusBarUpdate(agentVisible: Bool, mode: PreviewMode = .normal, motionFrozen: Bool = false) -> StatusBarUpdate {
        let modeValue: UInt8 = mode == .insert ? 1 : 0
        let working = agentVisible && !motionFrozen
        return StatusBarUpdate(
            contentKind: 0, mode: modeValue, cursorLine: 42, cursorCol: 9,
            lineCount: 1250, flags: 0x02, lspStatus: 1, gitBranch: "main",
            message: "", filetype: "elixir", errorCount: 0, warningCount: 2,
            modelName: agentVisible ? "claude-sonnet-4" : "", messageCount: agentVisible ? 6 : 0, sessionStatus: working ? 2 : 0,
            infoCount: 0, hintCount: 0, macroRecording: 0, parserStatus: 1, agentStatus: working ? 2 : 0,
            activeToolName: working ? "read" : "",
            gitAdded: 0, gitModified: 0, gitDeleted: 0,
            icon: "", iconColorR: 0x88, iconColorG: 0x57, iconColorB: 0xA6, filename: "editor.ex",
            backgroundSubagentCount: 0, backgroundSubagentLabel: "",
            modelineLeftSegments: statusLeftSegments(mode: mode),
            modelineRightSegments: statusRightSegments()
        )
    }

    public static func statusLeftSegments(mode: PreviewMode = .normal) -> [Wire.StatusBarSegment] {
        let modeSegment: Wire.StatusBarSegment
        switch mode {
        case .normal:
            modeSegment = Wire.StatusBarSegment(id: 0, kind: "mode", text: " NORMAL ", fgColor: 0x000000, bgColor: 0x7AA2F7, attrs: 1, command: "")
        case .insert:
            modeSegment = Wire.StatusBarSegment(id: 0, kind: "mode", text: " INSERT ", fgColor: 0x000000, bgColor: 0x9ECE6A, attrs: 1, command: "")
        }
        return [
            modeSegment,
            Wire.StatusBarSegment(id: 1, kind: "filename", text: "editor.ex ●", fgColor: 0xC0CAF5, bgColor: 0x000000, attrs: 0, command: "buffer_list", compact: "editor.ex ●", label: "lib/minga_editor/editor.ex, unsaved", icon: "file", detail: "lib/minga_editor"),
            Wire.StatusBarSegment(id: 2, kind: "git", text: "main", fgColor: 0xBB9AF7, bgColor: 0x000000, attrs: 0, command: "git_branch_picker", drop: 4, label: "Branch main, 11 changed lines", icon: "branch"),
            Wire.StatusBarSegment(id: 3, kind: "errors", text: "1", fgColor: 0xF7768E, bgColor: 0x000000, attrs: 0, command: "diagnostic_list", label: "1 error", icon: "error"),
            Wire.StatusBarSegment(id: 4, kind: "warnings", text: "2", fgColor: 0xE0AF68, bgColor: 0x000000, attrs: 0, command: "diagnostic_list", drop: 6, label: "2 warnings", icon: "warning"),
        ]
    }

    public static func statusRightSegments() -> [Wire.StatusBarSegment] {
        [
            Wire.StatusBarSegment(id: 0, kind: "mcp", text: "MCP on · 1 client", fgColor: 0xC0CAF5, bgColor: 0x000000, attrs: 0, command: "", compact: "MCP on", icon: "mcp"),
            Wire.StatusBarSegment(id: 1, kind: "filetype", text: "Elixir", fgColor: 0xC0CAF5, bgColor: 0x000000, attrs: 0, command: "set_language", drop: 2, icon: "filetype"),
            Wire.StatusBarSegment(id: 2, kind: "position", text: "Ln 42, Col 9", fgColor: 0xC0CAF5, bgColor: 0x000000, attrs: 0, command: "goto_line", drop: 3),
        ]
    }

    // MARK: - Data Builders

    public static func completionItems() -> [Wire.CompletionItem] {
        [
            Wire.CompletionItem(kind: 7, label: "defmodule", detail: "keyword"),
            Wire.CompletionItem(kind: 7, label: "defstruct", detail: "keyword"),
            Wire.CompletionItem(kind: 7, label: "defdelegate", detail: "keyword"),
            Wire.CompletionItem(kind: 2, label: "def", detail: "keyword"),
            Wire.CompletionItem(kind: 1, label: "Document", detail: "Minga.Buffer.Document"),
        ]
    }

    public static func gitStatusEntries() -> [GitStatusEntry] {
        [
            GitStatusEntry(pathHash: 1, section: .staged, status: .modified, path: "lib/minga/editor.ex"),
            GitStatusEntry(pathHash: 2, section: .staged, status: .added, path: "lib/minga/preview.ex"),
            GitStatusEntry(pathHash: 3, section: .staged, status: .deleted, path: "lib/minga/old_module.ex"),
            GitStatusEntry(pathHash: 4, section: .changed, status: .modified, path: "lib/minga/buffer/document.ex"),
            GitStatusEntry(pathHash: 5, section: .changed, status: .modified, path: "lib/minga/buffer/process.ex"),
            GitStatusEntry(pathHash: 6, section: .changed, status: .modified, path: "lib/minga/editor/render_pipeline.ex"),
            GitStatusEntry(pathHash: 7, section: .changed, status: .modified, path: "test/minga/editor/render_pipeline_test.exs"),
            GitStatusEntry(pathHash: 8, section: .changed, status: .renamed, path: "macos/Sources/Views/PreviewRegistry.swift"),
            GitStatusEntry(pathHash: 9, section: .untracked, status: .untracked, path: "lib/minga/new_feature.ex"),
            GitStatusEntry(pathHash: 10, section: .untracked, status: .untracked, path: "docs/SNAPSHOT_AUDIT.md"),
            GitStatusEntry(pathHash: 11, section: .untracked, status: .untracked, path: "zig/tests/fixtures/full_editor.bin"),
        ]
    }

    public static func fileTreeRawEntries() -> [Wire.FileTreeEntry] {
        [
            wireFileEntry(id: "lib", name: "lib", path: "/Users/dev/code/minga/lib", relPath: "lib", isDir: true, isExpanded: true, depth: 0, icon: "\u{F1247}", iconColor: 0x42A5F5),
            wireFileEntry(id: "lib/minga", name: "minga", path: "/Users/dev/code/minga/lib/minga", relPath: "lib/minga", isDir: true, isExpanded: true, depth: 1, icon: "\u{F0256}", iconColor: 0x78909C),
            wireFileEntry(id: "lib/minga/editor.ex", name: "editor.ex", path: "/Users/dev/code/minga/lib/minga/editor.ex", relPath: "lib/minga/editor.ex", isDir: false, depth: 2, icon: "\u{E62D}", iconColor: 0x9B59B6, isActive: true, gitStatus: 1),
            wireFileEntry(id: "lib/minga/buffer.ex", name: "buffer.ex", path: "/Users/dev/code/minga/lib/minga/buffer.ex", relPath: "lib/minga/buffer.ex", isDir: false, depth: 2, icon: "\u{E62D}", iconColor: 0x9B59B6, isDirty: true),
            wireFileEntry(id: "lib/minga/buffer", name: "buffer", path: "/Users/dev/code/minga/lib/minga/buffer", relPath: "lib/minga/buffer", isDir: true, isExpanded: true, depth: 2, icon: "\u{F0256}", iconColor: 0x78909C),
            wireFileEntry(id: "lib/minga/buffer/document.ex", name: "document.ex", path: "/Users/dev/code/minga/lib/minga/buffer/document.ex", relPath: "lib/minga/buffer/document.ex", isDir: false, depth: 3, icon: "\u{E62D}", iconColor: 0x9B59B6),
            wireFileEntry(id: "lib/minga/buffer/process.ex", name: "process.ex", path: "/Users/dev/code/minga/lib/minga/buffer/process.ex", relPath: "lib/minga/buffer/process.ex", isDir: false, depth: 3, icon: "\u{E62D}", iconColor: 0x9B59B6, gitStatus: 1),
            wireFileEntry(id: "lib/minga/mode", name: "mode", path: "/Users/dev/code/minga/lib/minga/mode", relPath: "lib/minga/mode", isDir: true, isExpanded: false, depth: 2, icon: "\u{F0256}", iconColor: 0x78909C),
            wireFileEntry(id: "lib/minga/editor", name: "editor", path: "/Users/dev/code/minga/lib/minga/editor", relPath: "lib/minga/editor", isDir: true, isExpanded: true, depth: 2, icon: "\u{F0256}", iconColor: 0x78909C),
            wireFileEntry(id: "lib/minga/editor/render_pipeline.ex", name: "render_pipeline.ex", path: "/Users/dev/code/minga/lib/minga/editor/render_pipeline.ex", relPath: "lib/minga/editor/render_pipeline.ex", isDir: false, depth: 3, icon: "\u{E62D}", iconColor: 0x9B59B6, gitStatus: 1),
            wireFileEntry(id: "macos", name: "macos", path: "/Users/dev/code/minga/macos", relPath: "macos", isDir: true, isExpanded: true, depth: 0, icon: "\u{F0256}", iconColor: 0xBDBDBD),
            wireFileEntry(id: "macos/Sources", name: "Sources", path: "/Users/dev/code/minga/macos/Sources", relPath: "macos/Sources", isDir: true, isExpanded: true, depth: 1, icon: "\u{F0256}", iconColor: 0x78909C),
            wireFileEntry(id: "macos/Sources/PreviewRegistry.swift", name: "PreviewRegistry.swift", path: "/Users/dev/code/minga/macos/Sources/PreviewRegistry.swift", relPath: "macos/Sources/PreviewRegistry.swift", isDir: false, depth: 2, icon: "\u{E755}", iconColor: 0xF05138, gitStatus: 1),
            wireFileEntry(id: "test", name: "test", path: "/Users/dev/code/minga/test", relPath: "test", isDir: true, isExpanded: false, depth: 0, icon: "\u{F1354}", iconColor: 0x66BB6A),
            wireFileEntry(id: "zig", name: "zig", path: "/Users/dev/code/minga/zig", relPath: "zig", isDir: true, isExpanded: false, depth: 0, icon: "\u{F0256}", iconColor: 0xF69A1B, isLastChild: true),
        ]
    }

    public static func agentChatMessages() -> [ChatMessageEntry] {
        [
            .user(id: 1, text: "The notification card should use our configured theme."),
            .thinking(id: 2, text: "Inspecting the SwiftUI chrome path and checking whether the notification background bypasses ThemeColors.", collapsed: false),
            .toolCall(id: 3, name: "read", summary: "macos/Sources/Views/NotificationCenterView.swift", status: 1, isError: false, collapsed: false, autoApprovedScope: 0, durationMs: 148, result: "Found .ultraThinMaterial on the card background.", previewKind: 0, previewLines: []),
            .assistant(id: 4, text: "I'll switch the card to theme.popupBg and keep severity as a themed border, so light and dark themes stay under BEAM control."),
            .styledToolCall(id: 5, name: "edit", summary: "Apply notification theme polish", status: 1, isError: false, collapsed: false, autoApprovedScope: 0, durationMs: 93, resultLines: [[styledRun(".background(theme.popupBg", 0x98, 0xBE, 0x65, bold: true), styledRun(", in: RoundedRectangle(cornerRadius: 10))", 0xBB, 0xC2, 0xCF)]], previewKind: 0, previewLines: []),
            .usage(id: 6, input: 128_000, output: 3_840, cacheRead: 64_000, cacheWrite: 1_280, costMicros: 431_000),
        ]
    }

    public static func styledRun(_ text: String, _ r: UInt8, _ g: UInt8, _ b: UInt8, bold: Bool = false) -> Wire.StyledTextRun {
        Wire.StyledTextRun(text: text, fgR: r, fgG: g, fgB: b, bgR: 0, bgG: 0, bgB: 0, bold: bold, italic: false, underline: false)
    }

    // MARK: - Wire Helpers

    public static func wireFileEntry(
        id: String,
        name: String,
        path: String,
        relPath: String,
        isDir: Bool,
        isExpanded: Bool = false,
        depth: UInt8,
        icon: String,
        iconColor: UInt32 = 0x6D8086,
        isActive: Bool = false,
        isDirty: Bool = false,
        isLastChild: Bool = false,
        gitStatus: UInt8 = 0,
        isEditing: Bool = false,
        editingType: UInt8 = 255,
        editingText: String = ""
    ) -> Wire.FileTreeEntry {
        Wire.FileTreeEntry(
            pathHash: UInt32(id.hashValue & 0x7FFFFFFF),
            id: id,
            path: path,
            isDir: isDir,
            isExpanded: isExpanded,
            isSelected: isActive,
            isFocused: false,
            isActive: isActive,
            isDirty: isDirty,
            isEditing: isEditing,
            isLastChild: isLastChild,
            depth: depth,
            gitStatus: gitStatus,
            diagnosticErrorCount: 0,
            diagnosticWarningCount: 0,
            diagnosticInfoCount: 0,
            diagnosticHintCount: 0,
            guides: Array(repeating: false, count: Int(depth)),
            icon: icon,
            iconColorR: UInt8((iconColor >> 16) & 0xFF),
            iconColorG: UInt8((iconColor >> 8) & 0xFF),
            iconColorB: UInt8(iconColor & 0xFF),
            name: name,
            relPath: relPath,
            editingType: editingType,
            editingText: editingText
        )
    }

    // MARK: - Servus. Onboarding Fixtures (#6096)

    public static func onboardingSnapshot(
        stepIndex: UInt8 = 0,
        editingModel: UInt8 = 0,
        theme: String = "catppuccin_frappe",
        fontFamily: String = "JetBrains Mono",
        customFontSelected: Bool = false,
        customFontText: String = "",
        customFontFocused: Bool = false,
        customFontStatus: UInt8 = 0,
        customFontStatusText: String = "",
        fontSize: UInt8 = 14,
        fontLigatures: Bool = true,
        fontZoomHint: String = "⌘+ and ⌘- zoom live anytime",
        saveError: String = "",
        newProjectVimKey: String = "SPC p n",
        reviewVimKey: String = "SPC a r",
        fontOptions: [OnboardingFontOption]? = nil
    ) -> OnboardingSnapshot {
        let isCUA = editingModel == 1
        let isAppearance = stepIndex == 1
        let keysSubtitle = isCUA ? "CUA" : "Vim · SPC"
        let shortTheme: String = switch theme {
        case "catppuccin_latte": "Latte"
        case "astrodark": "AstroDark"
        default: "Frappé"
        }
        let shortFont = fontFamily.split(separator: " ").first.map(String.init) ?? fontFamily
        let appearanceSubtitle = isAppearance ? "\(shortTheme) · \(shortFont) \(fontSize)" : "Up next"

        let steps = [
            OnboardingStep(id: "keys", label: "Keys", subtitle: keysSubtitle, completed: isAppearance),
            OnboardingStep(id: "appearance", label: "Appearance", subtitle: appearanceSubtitle, completed: false),
        ]

        let header = OnboardingHeader(
            headerSubtitle: "Set up once, edit anytime in ~/.config/minga/config.exs.",
            configPathDisplay: "~/.config/minga/config.exs",
            saveError: saveError,
            statusLabel: "\(stepIndex + 1) of 2"
        )

        let vimHints = [
            OnboardingKeyHint(key: "SPC", label: "leader", tone: isCUA ? 0 : 1),
            OnboardingKeyHint(key: "i", label: "compose", tone: isCUA ? 0 : 1),
            OnboardingKeyHint(key: "j/k", label: "navigate", tone: isCUA ? 0 : 1),
            OnboardingKeyHint(key: "g.", label: "act menu", tone: isCUA ? 0 : 1),
        ]
        let cuaHints = [
            OnboardingKeyHint(key: "⌘P", label: "files", tone: isCUA ? 1 : 0),
            OnboardingKeyHint(key: "⇧⌘P", label: "palette", tone: isCUA ? 1 : 0),
            OnboardingKeyHint(key: "⇧⌘N", label: "new project", tone: isCUA ? 1 : 0),
            OnboardingKeyHint(key: "⌘↩", label: "keep edit", tone: isCUA ? 1 : 0),
        ]
        let options = [
            OnboardingEditingModelOption(
                id: 0,
                title: "Vim and Doom leader",
                badge: "Recommended",
                description: "Modal editing in buffers, SPC as a discoverable mnemonic leader, and single-letter actions in review and agent lists.",
                selected: !isCUA,
                hints: vimHints
            ),
            OnboardingEditingModelOption(
                id: 1,
                title: "CUA (standard desktop)",
                badge: "No modes",
                description: "Type directly anywhere with native macOS shortcuts. Home focuses the prompt composer immediately on launch.",
                selected: isCUA,
                hints: cuaHints
            ),
        ]
        let keys = OnboardingKeysSection(
            editingModel: editingModel,
            options: options,
            previewTitle: "Live workflow preview",
            previewBadge: isCUA ? "CUA · MODELESS" : "NORMAL · VIM",
            previewRows: isCUA
                ? [
                    OnboardingPreviewRow(description: "Find any file across the project", key: "⌘P"),
                    OnboardingPreviewRow(description: "Open command palette", key: "⇧⌘P"),
                    OnboardingPreviewRow(description: "Create a new project with git init", key: "⇧⌘N"),
                    OnboardingPreviewRow(description: "Keep or reject Minga's edit at cursor", key: "⌘↩ / ⌘⌫"),
                ]
                : [
                    OnboardingPreviewRow(description: "Pause to open which-key with live counts", key: "SPC"),
                    OnboardingPreviewRow(description: "Focus Home composer or enter Insert in a file", key: "i"),
                    OnboardingPreviewRow(description: "Create a new project with git init", key: newProjectVimKey),
                    OnboardingPreviewRow(description: "Open Minga review beside your code", key: reviewVimKey),
                    OnboardingPreviewRow(description: "Keep or reject Minga's edit at cursor", key: "y / n"),
                ],
            paletteTitle: isCUA ? "Command palette (⇧⌘P)" : "Docked which-key (SPC)",
            paletteCrumb: isCUA ? "Agent actions ›" : "a agent ›",
            paletteItems: isCUA
                ? [
                    OnboardingPaletteItem(label: "Find a file", key: "⌘P", muted: false),
                    OnboardingPaletteItem(label: "New project", key: "⇧⌘N", muted: false),
                    OnboardingPaletteItem(label: "Review edits", key: "⇧⌘R", muted: false),
                    OnboardingPaletteItem(label: "File tree", key: "⌘B", muted: false),
                ]
                : [
                    OnboardingPaletteItem(label: "Agent ›", key: "a", muted: true),
                    OnboardingPaletteItem(label: "Project ›", key: "p", muted: true),
                    OnboardingPaletteItem(
                        label: "New project",
                        key: newProjectVimKey.hasPrefix("SPC ") ? String(newProjectVimKey.dropFirst(4)) : newProjectVimKey,
                        muted: false
                    ),
                    OnboardingPaletteItem(
                        label: "Review",
                        key: reviewVimKey.hasPrefix("SPC ") ? String(reviewVimKey.dropFirst(4)) : reviewVimKey,
                        muted: false
                    ),
                ]
        )

        let sampleLines = [
            OnboardingConfigPreviewLine(lineNumber: 41, isActiveStep: true, twistKind: 0, tokens: [
                OnboardingToken(text: "def ", tone: 16),
                OnboardingToken(text: "classify", tone: 17),
                OnboardingToken(text: "(status, headers) ", tone: 24),
                OnboardingToken(text: "when ", tone: 16),
                OnboardingToken(text: "status ", tone: 24),
                OnboardingToken(text: ">= ", tone: 22),
                OnboardingToken(text: "429 ", tone: 20),
                OnboardingToken(text: "do", tone: 16),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 42, isActiveStep: true, twistKind: 2, tokens: [
                OnboardingToken(text: "  headers ", tone: 24),
                OnboardingToken(text: "|> ", tone: 22),
                OnboardingToken(text: "retry_after_ms()", tone: 17),
                OnboardingToken(text: " |> ", tone: 22),
                OnboardingToken(text: "case ", tone: 16),
                OnboardingToken(text: "do", tone: 16),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 43, isActiveStep: true, twistKind: 3, tokens: [
                OnboardingToken(text: "    {:ok, ms} ", tone: 24),
                OnboardingToken(text: "when ", tone: 16),
                OnboardingToken(text: "ms ", tone: 24),
                OnboardingToken(text: "!= ", tone: 22),
                OnboardingToken(text: "0 ", tone: 20),
                OnboardingToken(text: "-> ", tone: 22),
                OnboardingToken(text: "{:retry_in, ms}", tone: 19),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 44, isActiveStep: true, twistKind: 4, tokens: [
                OnboardingToken(text: "    :none ", tone: 23),
                OnboardingToken(text: "-> ", tone: 22),
                OnboardingToken(text: "{:backoff, jitter()}", tone: 19),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 45, isActiveStep: true, twistKind: 0, tokens: [
                OnboardingToken(text: "  end", tone: 16),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 46, isActiveStep: true, twistKind: 0, tokens: [
                OnboardingToken(text: "end", tone: 16),
            ]),
        ]
        let appearance = OnboardingAppearanceSection(
            theme: theme,
            themeOptions: [
                OnboardingThemeOption(id: "catppuccin_frappe", label: "Catppuccin Frappé", description: "Balanced low-glare dark (default)", selected: theme == "catppuccin_frappe"),
                OnboardingThemeOption(id: "catppuccin_latte", label: "Catppuccin Latte", description: "Warm daylight theme tuned for light contrast", selected: theme == "catppuccin_latte"),
                OnboardingThemeOption(id: "astrodark", label: "AstroDark", description: "High-contrast deep charcoal canvas", selected: theme == "astrodark"),
            ],
            fontFamily: fontFamily,
            fontOptions: fontOptions ?? [
                OnboardingFontOption(name: "JetBrains Mono", bundled: true, installed: true, selected: !customFontSelected && fontFamily == "JetBrains Mono"),
                OnboardingFontOption(name: "Menlo", bundled: false, installed: true, selected: !customFontSelected && fontFamily == "Menlo"),
            ],
            customFontSelected: customFontSelected,
            customFontText: customFontText,
            customFontFocused: customFontFocused,
            customFontStatus: customFontStatus,
            customFontStatusText: customFontStatusText,
            fontSize: fontSize,
            fontLigatures: fontLigatures,
            fontZoomHint: fontZoomHint,
            ligatureSample: "|> -> != <= >= =>",
            sampleLines: sampleLines
        )

        let configLines = [
            OnboardingConfigPreviewLine(lineNumber: 1, isActiveStep: false, twistKind: 0, tokens: [
                OnboardingToken(text: "use", tone: 16),
                OnboardingToken(text: " Minga.Config", tone: 27),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 2, isActiveStep: !isAppearance, twistKind: 0, tokens: [
                OnboardingToken(text: "set", tone: 16),
                OnboardingToken(text: " :editing_model", tone: 23),
                OnboardingToken(text: ", ", tone: 25),
                OnboardingToken(text: isCUA ? ":cua" : ":vim", tone: 23),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 3, isActiveStep: isAppearance, twistKind: 0, tokens: [
                OnboardingToken(text: "set", tone: 16),
                OnboardingToken(text: " :theme", tone: 23),
                OnboardingToken(text: ", ", tone: 25),
                OnboardingToken(text: ":\(theme)", tone: 23),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 4, isActiveStep: isAppearance, twistKind: 0, tokens: [
                OnboardingToken(text: "set", tone: 16),
                OnboardingToken(text: " :font_size", tone: 23),
                OnboardingToken(text: ", ", tone: 25),
                OnboardingToken(text: "\(fontSize)", tone: 20),
            ]),
        ]

        let nav = OnboardingNav(
            canBack: isAppearance,
            canNext: true,
            nextLabel: isAppearance ? "Finish" : "Next: Appearance",
            nextKey: "↩",
            backLabel: isAppearance ? "Back" : "",
            backKey: isAppearance ? "⌫" : "",
            skipLabel: "Skip with defaults",
            skipKey: "esc",
            footerMoveKey: isCUA ? "↑↓" : "j/k",
            footerMoveLabel: "move",
            footerNextKey: "↩",
            footerNextLabel: isAppearance ? "finish" : "next"
        )

        return OnboardingSnapshot(
            stepIndex: stepIndex,
            steps: steps,
            header: header,
            keys: keys,
            appearance: appearance,
            configPreviewLines: configLines,
            nav: nav
        )
    }

    public static func onboardingAiSnapshot(
        theme: String = "catppuccin_frappe",
        plugins: [OnboardingAiPlugin]? = nil,
        appleIntelligence: OnboardingAppleIntelligence? = nil,
        oauth: OnboardingOAuthState = OnboardingOAuthState(status: 0, error: "", statusLabel: "Not connected", actionLabel: "Sign in"),
        savedApiKeys: [OnboardingSavedApiKey] = [
            OnboardingSavedApiKey(providerID: "anthropic", providerLabel: "Anthropic", maskedValue: "sk-ant-••••4f2a"),
        ],
        gateway: OnboardingGateway? = nil,
        finish: OnboardingFinishResult = OnboardingFinishResult()
    ) -> OnboardingSnapshot {
        let base = onboardingSnapshot(stepIndex: 1, theme: theme)
        let steps = [
            OnboardingStep(id: "keys", label: "Keys", subtitle: "Vim · SPC", completed: true),
            OnboardingStep(id: "appearance", label: "Appearance", subtitle: "Frappé · 14", completed: true),
            OnboardingStep(id: "ai", label: "AI and models", subtitle: "1 API key", completed: false),
        ]
        let header = OnboardingHeader(
            headerSubtitle: base.header.headerSubtitle,
            configPathDisplay: base.header.configPathDisplay,
            saveError: "",
            statusLabel: "3 of 3"
        )
        let resolvedPlugins = plugins ?? [
            OnboardingAiPlugin(
                id: "claude_bridge",
                name: "Claude Code",
                description: "Official Anthropic coding agent plugin.",
                cliName: "claude",
                cliStatus: 1,
                cliStatusText: "claude detected",
                installGuidance: "",
                selected: true,
                restartHint: "Takes effect after next launch."
            ),
            OnboardingAiPlugin(
                id: "minga_antigravity",
                name: "Antigravity",
                description: "Official Google Antigravity plugin.",
                cliName: "agy",
                cliStatus: 2,
                cliStatusText: "agy not found",
                installGuidance: "Install agy and sign in once",
                selected: false,
                restartHint: ""
            ),
        ]
        let resolvedApple = appleIntelligence ?? OnboardingAppleIntelligence(
            visible: true,
            status: 1,
            reason: "",
            selected: false,
            canToggle: true,
            sourceLabel: "",
            label: "Use Apple Intelligence as default"
        )
        let resolvedGateway = gateway ?? OnboardingGateway(
            expanded: false,
            hasExisting: true,
            existingGuidance: "Edit or remove existing gateways in config.exs. Rotate tokens or reconnect in /model."
        )
        let ai = OnboardingAiSection(
            plugins: resolvedPlugins,
            appleIntelligence: resolvedApple,
            oauth: oauth,
            apiKeyProviders: [
                OnboardingApiKeyProvider(id: "anthropic", label: "Anthropic", placeholder: "Anthropic API key"),
                OnboardingApiKeyProvider(id: "openai", label: "OpenAI", placeholder: "OpenAI API key"),
                OnboardingApiKeyProvider(id: "google", label: "Google", placeholder: "Google API key"),
            ],
            savedApiKeys: savedApiKeys,
            gateway: resolvedGateway,
            credentialsNote: "Saved API keys and completed OAuth sign-ins survive Cancel.",
            configPreviewFootnote: "API keys and gateway tokens live in credentials.json. OAuth lives in oauth.json. Immediate saves survive Cancel."
        )
        let configLines = [
            OnboardingConfigPreviewLine(lineNumber: 1, isActiveStep: false, twistKind: 0, tokens: [
                OnboardingToken(text: "use", tone: 16),
                OnboardingToken(text: " Minga.Config", tone: 27),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 2, isActiveStep: false, twistKind: 0, tokens: [
                OnboardingToken(text: "set", tone: 16),
                OnboardingToken(text: " :theme", tone: 23),
                OnboardingToken(text: ", :\(theme)", tone: 23),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 3, isActiveStep: true, twistKind: 2, tokens: [
                OnboardingToken(text: "# Work gateway (token in credentials.json)", tone: 21),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 4, isActiveStep: true, twistKind: 3, tokens: [
                OnboardingToken(text: "model_gateway", tone: 16),
                OnboardingToken(text: " :work", tone: 23),
                OnboardingToken(text: ", base_url: \"https://llm-proxy.company.internal/v1\"", tone: 19),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 5, isActiveStep: true, twistKind: 4, tokens: [
                OnboardingToken(text: "  models: [{\"claude-sonnet-4\", context_window: 200_000, max_output: 16_384, tools: true}]", tone: 19),
            ]),
        ]
        let nav = OnboardingNav(
            canBack: true,
            canNext: true,
            nextLabel: "Finish",
            nextKey: "↩",
            backLabel: "Back",
            backKey: "⌫",
            skipLabel: "Skip with defaults",
            skipKey: "esc",
            footerMoveKey: "j/k",
            footerMoveLabel: "move",
            footerNextKey: "↩",
            footerNextLabel: "finish"
        )
        return OnboardingSnapshot(
            stepIndex: 2,
            steps: steps,
            header: header,
            keys: base.keys,
            appearance: base.appearance,
            configPreviewLines: configLines,
            nav: nav,
            ai: ai,
            finish: finish
        )
    }

    public static func onboardingIntegrationsSnapshot(
        theme: String = "catppuccin_frappe",
        mcpMode: UInt8 = 1,
        mcpSummary: String? = nil,
        harnesses: [OnboardingMcpHarness]? = nil,
        remoteHosts: [OnboardingRemoteHost] = [],
        remoteDraft: String = "",
        canAddRemote: Bool = false,
        remoteError: String = "",
        finish: OnboardingFinishResult = OnboardingFinishResult()
    ) -> OnboardingSnapshot {
        let base = onboardingAiSnapshot(theme: theme)
        let steps = [
            OnboardingStep(id: "keys", label: "Keys", subtitle: "Vim · SPC", completed: true),
            OnboardingStep(id: "appearance", label: "Appearance", subtitle: "Frappé · 14", completed: true),
            OnboardingStep(id: "ai", label: "AI and models", subtitle: "1 API key", completed: true),
            OnboardingStep(id: "integrations", label: "Integrations", subtitle: mcpMode == 0 ? "Optional" : "MCP", completed: false),
        ]
        let header = OnboardingHeader(
            headerSubtitle: base.header.headerSubtitle,
            configPathDisplay: base.header.configPathDisplay,
            saveError: "",
            statusLabel: "4 of 4"
        )
        let resolvedSummary = mcpSummary ?? {
            switch mcpMode {
            case 0: return "Local MCP server is off. External AI tools cannot connect to Minga."
            case 2: return "Agents can read open buffers and manage editor sessions over local MCP."
            default: return "Agents can inspect open buffers, diagnostics, and project files in read-only mode."
            }
        }()
        let resolvedHarnesses = harnesses ?? [
            OnboardingMcpHarness(
                id: "claude",
                label: "Claude Code",
                detected: false,
                selectable: false,
                selected: false,
                installHint: "Install the Claude Code CLI (claude on PATH) to enable automatic MCP setup."
            ),
            OnboardingMcpHarness(
                id: "antigravity",
                label: "Antigravity",
                detected: false,
                selectable: true,
                selected: false,
                installHint: ""
            ),
            OnboardingMcpHarness(
                id: "codex",
                label: "Codex",
                detected: false,
                selectable: false,
                selected: false,
                installHint: "Install the Codex CLI (codex on PATH) to enable automatic MCP setup."
            ),
            OnboardingMcpHarness(
                id: "cursor",
                label: "Cursor",
                detected: false,
                selectable: true,
                selected: false,
                installHint: ""
            ),
        ]
        let integrations = OnboardingIntegrationsSection(
            mcpMode: mcpMode,
            mcpSummary: resolvedSummary,
            harnesses: resolvedHarnesses,
            remoteHosts: remoteHosts,
            remoteDraft: remoteDraft,
            canAddRemote: canAddRemote,
            remoteError: remoteError
        )
        let modeAtom = mcpMode == 0 ? ":off" : (mcpMode == 2 ? ":sessions" : ":read_only")
        let configLines = [
            OnboardingConfigPreviewLine(lineNumber: 1, isActiveStep: false, twistKind: 0, tokens: [
                OnboardingToken(text: "use", tone: 16),
                OnboardingToken(text: " Minga.Config", tone: 27),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 2, isActiveStep: false, twistKind: 0, tokens: [
                OnboardingToken(text: "set", tone: 16),
                OnboardingToken(text: " :theme", tone: 23),
                OnboardingToken(text: ", :\(theme)", tone: 23),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 3, isActiveStep: false, twistKind: 0, tokens: [
                OnboardingToken(text: "set", tone: 16),
                OnboardingToken(text: " :font_family", tone: 23),
                OnboardingToken(text: ", \"JetBrains Mono\"", tone: 19),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 4, isActiveStep: false, twistKind: 0, tokens: [
                OnboardingToken(text: "set", tone: 16),
                OnboardingToken(text: " :font_size", tone: 23),
                OnboardingToken(text: ", 14", tone: 20),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 5, isActiveStep: true, twistKind: 2, tokens: [
                OnboardingToken(text: "# Local MCP server for external harnesses", tone: 21),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 6, isActiveStep: true, twistKind: 4, tokens: [
                OnboardingToken(text: "set", tone: 16),
                OnboardingToken(text: " :mcp_server", tone: 23),
                OnboardingToken(text: ", \(modeAtom)", tone: 23),
            ]),
        ]
        let nav = OnboardingNav(
            canBack: true,
            canNext: true,
            nextLabel: "Finish",
            nextKey: "↩",
            backLabel: "Back",
            backKey: "⌫",
            skipLabel: "Skip with defaults",
            skipKey: "esc",
            footerMoveKey: "j/k",
            footerMoveLabel: "move",
            footerNextKey: "↩",
            footerNextLabel: "finish"
        )
        return OnboardingSnapshot(
            stepIndex: 3,
            steps: steps,
            header: header,
            keys: base.keys,
            appearance: base.appearance,
            configPreviewLines: configLines,
            nav: nav,
            ai: base.ai,
            finish: finish,
            integrations: integrations
        )
    }

    public static func onboardingExtrasSnapshot(
        theme: String = "catppuccin_frappe",
        installCli: Bool = true,
        cliAlreadyInstalled: Bool = false,
        cliStatusNote: String = "Ready to link minga into /usr/local/bin/minga.",
        approvalMode: UInt8 = 0,
        sandboxEnabled: Bool = true,
        sandboxAvailable: Bool = true,
        sandboxStatusNote: String = "Seatbelt (sandbox-exec) is available to confine shell commands.",
        sandboxTooltip: String = "OS sandboxing confines agent shell commands using Seatbelt (sandbox-exec) on macOS or Bubblewrap (bwrap) on Linux.",
        extensionSource: UInt8 = 0,
        extensions: [OnboardingExtensionOption]? = nil,
        finishTasks: [OnboardingFinishTask] = [],
        finish: OnboardingFinishResult = OnboardingFinishResult()
    ) -> OnboardingSnapshot {
        let base = onboardingIntegrationsSnapshot(theme: theme)
        let steps = [
            OnboardingStep(id: "keys", label: "Keys", subtitle: "Vim · SPC", completed: true),
            OnboardingStep(id: "appearance", label: "Appearance", subtitle: "Frappé · 14", completed: true),
            OnboardingStep(id: "ai", label: "AI and models", subtitle: "1 API key", completed: true),
            OnboardingStep(id: "integrations", label: "Integrations", subtitle: "MCP RO", completed: true),
            OnboardingStep(id: "extras", label: "Extras", subtitle: "CLI · Sandbox", completed: false),
        ]
        let header = OnboardingHeader(
            headerSubtitle: base.header.headerSubtitle,
            configPathDisplay: base.header.configPathDisplay,
            saveError: "",
            statusLabel: "5 of 5"
        )
        let resolvedExtensions = extensions ?? [
            OnboardingExtensionOption(
                id: "git_extended",
                label: "GitExtended",
                recommended: true,
                selected: true,
                supportsHex: false,
                supportedSourcesNote: "Git only until a compatible Hex release is confirmed."
            ),
            OnboardingExtensionOption(
                id: "org_mode",
                label: "Org Mode",
                recommended: false,
                selected: false,
                supportsHex: false,
                supportedSourcesNote: "Git only until a compatible Hex release is confirmed."
            ),
            OnboardingExtensionOption(
                id: "knowledge_graph",
                label: "Knowledge Graph",
                recommended: false,
                selected: false,
                supportsHex: false,
                supportedSourcesNote: "Git only until a compatible Hex release is confirmed."
            ),
        ]
        let extras = OnboardingExtrasSection(
            installCli: installCli,
            cliAlreadyInstalled: cliAlreadyInstalled,
            cliStatusNote: cliStatusNote,
            approvalMode: approvalMode,
            sandboxEnabled: sandboxEnabled,
            sandboxAvailable: sandboxAvailable,
            sandboxStatusNote: sandboxStatusNote,
            sandboxTooltip: sandboxTooltip,
            extensionSource: extensionSource,
            extensions: resolvedExtensions,
            finishTasks: finishTasks
        )
        let configLines = base.configPreviewLines + [
            OnboardingConfigPreviewLine(lineNumber: 7, isActiveStep: true, twistKind: 2, tokens: [
                OnboardingToken(text: "# Agent safety", tone: 21),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 8, isActiveStep: true, twistKind: 3, tokens: [
                OnboardingToken(text: "set", tone: 16),
                OnboardingToken(text: " :agent_sandbox_enabled", tone: 23),
                OnboardingToken(text: ", \(sandboxEnabled ? "true" : "false")", tone: 23),
            ]),
            OnboardingConfigPreviewLine(lineNumber: 9, isActiveStep: true, twistKind: 4, tokens: [
                OnboardingToken(text: "extension", tone: 16),
                OnboardingToken(text: " :minga_git_extended", tone: 23),
                OnboardingToken(text: ", \(extensionSource == 0 ? "hex" : "git"): \"minga_git_extended\"", tone: 19),
            ]),
        ]
        let nav = OnboardingNav(
            canBack: finish.phase == 0,
            canNext: finish.phase == 0,
            nextLabel: finish.phase == 1 ? "Saving…" : "Finish",
            nextKey: finish.phase == 1 ? "" : "↩",
            backLabel: finish.phase == 0 ? "Back" : "",
            backKey: finish.phase == 0 ? "⌫" : "",
            skipLabel: "Skip with defaults",
            skipKey: "esc",
            footerMoveKey: "j/k",
            footerMoveLabel: "move",
            footerNextKey: finish.phase == 1 ? "" : "↩",
            footerNextLabel: finish.phase == 1 ? "" : "finish"
        )
        return OnboardingSnapshot(
            stepIndex: 4,
            steps: steps,
            header: header,
            keys: base.keys,
            appearance: base.appearance,
            configPreviewLines: configLines,
            nav: nav,
            ai: base.ai,
            finish: finish,
            integrations: base.integrations,
            extras: extras
        )
    }
}
