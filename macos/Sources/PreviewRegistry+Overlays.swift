import MingaUI
import SwiftUI
import MingaProtocol

@MainActor
extension PreviewRegistry {

    // MARK: - CompletionOverlay

    static func completionPreview() -> some View {
        let theme = PreviewFixtures.theme()

        return completionPopupPreview()
            .frame(width: 400, height: 300)
            .background(theme.editorBg)
            .environment(theme)
    }

    static func completionPopupPreview() -> some View {
        let state = CompletionState()
        state.update(
            visible: true, anchorRow: 5, anchorCol: 10, selectedIndex: 1,
            rawItems: [
                Wire.CompletionItem(kind: 7, label: "defmodule", detail: "keyword"),
                Wire.CompletionItem(kind: 7, label: "defstruct", detail: "keyword"),
                Wire.CompletionItem(kind: 7, label: "defdelegate", detail: "keyword"),
                Wire.CompletionItem(kind: 2, label: "def", detail: "keyword"),
                Wire.CompletionItem(kind: 1, label: "Document", detail: "Minga.Buffer.Document"),
            ],
            documentation: [Wire.HoverLine(lineType: .text, segments: [Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "Defines a struct for the module. Fields are given as a keyword list.")])]
        )

        return CompletionOverlay(state: state, sendAction: { _ in })
    }

    // MARK: - PickerOverlay

    static func pickerPreview() -> some View {
        let theme = ThemeColors()
        theme.applySlots(catppuccinFrappeSlots())
        let state = PickerState()
        state.update(
            visible: true,
            selectedIndex: 1,
            filteredCount: 5,
            totalCount: 42,
            title: "Find File",
            query: "edit",
            hasPreview: false,
            rawItems: [
                Wire.PickerItem(iconColor: 0x98BE65, flags: 0, label: "\u{f0e7}editor.ex", description: "lib/minga/editor.ex", annotation: "", matchPositions: [1, 2, 3, 4]),
                Wire.PickerItem(iconColor: 0x98BE65, flags: 0x01, label: "\u{f0e7}editor_test.exs", description: "test/minga/editor_test.exs", annotation: "test", matchPositions: [1, 2, 3, 4]),
                Wire.PickerItem(iconColor: 0x51AFEF, flags: 0, label: "\u{f0e7}EditorNSView.swift", description: "macos/Sources/EditorNSView.swift", annotation: "swift", matchPositions: [1, 2, 3, 4]),
                Wire.PickerItem(iconColor: 0xECBE7B, flags: 0, label: "\u{f085}edit_mode.ex", description: "lib/minga/mode/edit_mode.ex", annotation: "", matchPositions: [1, 2, 3, 4]),
                Wire.PickerItem(iconColor: 0xC678DD, flags: 0, label: "\u{f0e7}editor_config.ex", description: "lib/minga/editor/config.ex", annotation: "", matchPositions: [1, 2, 3, 4]),
            ],
            modePrefix: "",
            labelStyle: .monospaced
        )

        return ZStack {
            theme.editorBg
            PickerOverlay(state: state, sendAction: { _ in })
        }
        .frame(width: 780, height: 400)
        .clipped()
        .environment(\.themeColors, theme)
    }

    static func pickerCommandsPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = PickerState()
        let items: [Wire.PickerItem] = [
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Save current file", description: ":save", annotation: "SPC f s", matchPositions: [], activationID: 1, group: "Recent"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Search text across project files", description: ":project_search", annotation: "SPC s p", matchPositions: [], activationID: 2, group: "Recent"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Open git status sidebar", description: ":git_status", annotation: "SPC g g", matchPositions: [], activationID: 3, group: "Recent"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Find or create a file in the project", description: ":find_file", annotation: "SPC SPC", matchPositions: [], activationID: 4, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Switch buffer or file (Pinned, Changed, Recent)", description: ":find_file_switcher", annotation: "SPC ,", matchPositions: [], activationID: 5, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Open a recently visited file", description: ":project_recent_files", annotation: "SPC f r", matchPositions: [], activationID: 6, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Close active buffer", description: ":kill_buffer", annotation: "SPC b k", matchPositions: [], activationID: 7, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Reload buffer from disk", description: ":revert_buffer", annotation: "SPC b r", matchPositions: [], activationID: 8, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "List diagnostics for current buffer", description: ":diagnostics_list", annotation: "SPC c x", matchPositions: [], activationID: 9, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Go to symbol definition", description: ":lsp_definition", annotation: "SPC c d", matchPositions: [], activationID: 10, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Find all references to symbol under cursor", description: ":lsp_references", annotation: "SPC c D", matchPositions: [], activationID: 11, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Format current buffer", description: ":format_buffer", annotation: "SPC c f", matchPositions: [], activationID: 12, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Split active window vertically", description: ":split_vertical", annotation: "SPC w v", matchPositions: [], activationID: 13, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Close focused window", description: ":window_close", annotation: "SPC w d", matchPositions: [], activationID: 14, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Toggle project file tree sidebar", description: ":toggle_file_tree", annotation: "SPC o p", matchPositions: [], activationID: 15, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "List extensions and background installs", description: ":extension_list", annotation: "SPC h e l", matchPositions: [], activationID: 16, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Pick active color theme", description: ":theme_picker", annotation: "SPC h t", matchPositions: [], activationID: 17, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Pick agent model and effort", description: ":agent_pick_model", annotation: "SPC m m", matchPositions: [], activationID: 18, group: "All commands"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Reload ~/.config/minga/config.exs", description: ":reload_config", annotation: "", matchPositions: [], activationID: 19, group: "All commands"),
        ]
        state.update(
            visible: true,
            selectedIndex: 0,
            filteredCount: UInt16(items.count),
            totalCount: UInt16(items.count),
            title: "Commands",
            query: "",
            hasPreview: false,
            rawItems: items,
            modePrefix: "",
            activationGeneration: 1,
            hints: [
                Wire.KeyHint(keys: "↩", word: "run"),
                Wire.KeyHint(keys: "⌃.", word: "actions"),
                Wire.KeyHint(keys: "⌃J ⌃K", word: "move"),
                Wire.KeyHint(keys: "esc", word: "close"),
            ],
            rowLayout: .alignedRail,
            labelStyle: .proportional,
            placeholder: "Filter by description, command, or key…"
        )

        return ZStack {
            theme.roleColor(.surface)
            PickerOverlay(state: state, sendAction: { _ in })
        }
        .frame(width: 960, height: 640)
        .clipped()
        .environment(\.themeColors, theme)
    }

    static func pickerOptionsPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = PickerState()
        let items: [Wire.PickerItem] = [
            Wire.PickerItem(iconColor: 0, flags: 0, label: "line_numbers", description: ":relative", annotation: "Line number style (none, absolute, relative)", matchPositions: [], activationID: 1, status: "modified", statusTone: .warn, group: "Modified"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "tab_width", description: "2", annotation: "Number of spaces per tab stop", matchPositions: [], activationID: 2, status: "modified", statusTone: .warn, group: "Modified"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "theme", description: ":catppuccin_frappe", annotation: "Active editor color theme", matchPositions: [], activationID: 3, status: "modified", statusTone: .warn, group: "Modified"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "auto_indent", description: "true", annotation: "Automatically indent new lines", matchPositions: [], activationID: 4, group: "All Options"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "scroll_margin", description: "5", annotation: "Minimum lines kept above and below cursor", matchPositions: [], activationID: 5, group: "All Options"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "wrap_lines", description: "false", annotation: "Soft-wrap long lines at viewport edge", matchPositions: [], activationID: 6, group: "All Options"),
        ]
        state.update(
            visible: true, selectedIndex: 0, filteredCount: UInt16(items.count), totalCount: UInt16(items.count),
            title: "Options", query: "", hasPreview: false, rawItems: items, activationGeneration: 1,
            hints: [Wire.KeyHint(keys: "↩", word: "describe"), Wire.KeyHint(keys: "⌃J ⌃K", word: "move"), Wire.KeyHint(keys: "esc", word: "close")],
            rowLayout: .alignedValueRail, labelStyle: .monospaced, placeholder: "Filter options or values…"
        )
        return ZStack {
            theme.roleColor(.surface)
            PickerOverlay(state: state, sendAction: { _ in })
        }
        .frame(width: 960, height: 480)
        .clipped()
        .environment(\.themeColors, theme)
    }

    static func pickerSymbolsPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = PickerState()
        let items: [Wire.PickerItem] = [
            Wire.PickerItem(iconColor: 0, flags: 0, label: "M MingaEditor.PickerUI", description: ":1", annotation: "module", matchPositions: [], activationID: 1),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "ƒ open_result", description: ":109", annotation: "function", matchPositions: [], activationID: 2),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "ƒ admit_picker_open", description: ":142", annotation: "function", matchPositions: [], activationID: 3),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "ƒ open_source", description: ":178", annotation: "function", matchPositions: [], activationID: 4),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "✓ rejects modal open when busy", description: ":289", annotation: "test", matchPositions: [], activationID: 5),
        ]
        state.update(
            visible: true, selectedIndex: 1, filteredCount: UInt16(items.count), totalCount: UInt16(items.count),
            title: "Document symbols", query: "", hasPreview: false, rawItems: items, activationGeneration: 1,
            hints: [Wire.KeyHint(keys: "↩", word: "jump"), Wire.KeyHint(keys: "⌃J ⌃K", word: "move"), Wire.KeyHint(keys: "esc", word: "close")],
            rowLayout: .alignedRail, labelStyle: .monospaced, placeholder: "Filter symbols…"
        )
        return ZStack {
            theme.roleColor(.surface)
            PickerOverlay(state: state, sendAction: { _ in })
        }
        .frame(width: 960, height: 420)
        .clipped()
        .environment(\.themeColors, theme)
    }

    static func pickerCodeActionsPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = PickerState()
        let items: [Wire.PickerItem] = [
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Alias Minga.Buffer", description: "", annotation: "", matchPositions: [], activationID: 1, status: "preferred", statusTone: .ready, group: "Quick Fixes"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Prefix unused variable with _", description: "", annotation: "", matchPositions: [], activationID: 2, group: "Quick Fixes"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Extract into private function", description: "", annotation: "", matchPositions: [], activationID: 3, group: "Refactor"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Organize module aliases", description: "", annotation: "", matchPositions: [], activationID: 4, group: "Source"),
        ]
        state.update(
            visible: true, selectedIndex: 0, filteredCount: UInt16(items.count), totalCount: UInt16(items.count),
            title: "Code Actions", query: "", hasPreview: false, rawItems: items, activationGeneration: 1,
            hints: [Wire.KeyHint(keys: "↩", word: "apply"), Wire.KeyHint(keys: "⌃J ⌃K", word: "move"), Wire.KeyHint(keys: "esc", word: "close")],
            rowLayout: .inline, labelStyle: .proportional, placeholder: "Filter actions…"
        )
        return ZStack {
            theme.roleColor(.surface)
            PickerOverlay(state: state, sendAction: { _ in })
        }
        .frame(width: 960, height: 420)
        .clipped()
        .environment(\.themeColors, theme)
    }

    static func pickerThemePreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = PickerState()
        let items: [Wire.PickerItem] = [
            Wire.PickerItem(iconColor: 0, flags: 0, label: "\u{f03d8} Astrodark", description: "AstroNvim", annotation: "", matchPositions: [], activationID: 1, group: "Dark"),
            Wire.PickerItem(iconColor: 0, flags: 0x08, label: "\u{f03d8} Catppuccin Frappe", description: "Catppuccin", annotation: "", matchPositions: [], activationID: 2, status: "current", statusTone: .neutral, group: "Dark"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "\u{f03d8} Catppuccin Latte", description: "Catppuccin", annotation: "", matchPositions: [], activationID: 3, group: "Light"),
        ]
        state.update(
            visible: true, selectedIndex: 1, filteredCount: UInt16(items.count), totalCount: UInt16(items.count),
            title: "Theme", query: "", hasPreview: false, rawItems: items, activationGeneration: 1,
            hints: [Wire.KeyHint(keys: "↩", word: "apply"), Wire.KeyHint(keys: "⌃J ⌃K", word: "move"), Wire.KeyHint(keys: "esc", word: "close")],
            rowLayout: .alignedRail, labelStyle: .proportional, placeholder: "Filter themes…"
        )
        return ZStack {
            theme.roleColor(.surface)
            PickerOverlay(state: state, sendAction: { _ in })
        }
        .frame(width: 960, height: 400)
        .clipped()
        .environment(\.themeColors, theme)
    }

    static func pickerSwitchBufferPreview(themeSlots: [(UInt8, UInt8, UInt8, UInt8)] = catppuccinFrappeSlots()) -> some View {
        let theme = ThemeColors()
        theme.applySlots(themeSlots)
        let state = PickerState()
        let items: [Wire.PickerItem] = [
            Wire.PickerItem(iconColor: 0x98BE65, flags: 0x08, label: "\u{f0e7} picker_ui.ex", description: "lib/minga_editor/", annotation: "", matchPositions: [], activationID: 1, status: "modified", statusTone: .warn),
            Wire.PickerItem(iconColor: 0x51AFEF, flags: 0, label: "\u{f0e7} PickerOverlay.swift", description: "macos/Sources/Views/Overlays/", annotation: "", matchPositions: [], activationID: 2),
            Wire.PickerItem(iconColor: 0xECBE7B, flags: 0, label: "\u{f0e7} README.md", description: "./", annotation: "", matchPositions: [], activationID: 3, status: "read-only", statusTone: .neutral),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Untitled-1", description: "defmodule Scratch do", annotation: "", matchPositions: [], activationID: 4),
        ]
        state.update(
            visible: true, selectedIndex: 0, filteredCount: UInt16(items.count), totalCount: UInt16(items.count),
            title: "Switch buffer", query: "", hasPreview: false, rawItems: items, activationGeneration: 1,
            hints: [Wire.KeyHint(keys: "↩", word: "switch"), Wire.KeyHint(keys: "⌃.", word: "actions"), Wire.KeyHint(keys: "⌃J ⌃K", word: "move"), Wire.KeyHint(keys: "esc", word: "close")],
            rowLayout: .alignedRail, labelStyle: .monospaced, placeholder: "Filter buffers…"
        )
        return ZStack {
            theme.roleColor(.surface)
            PickerOverlay(state: state, sendAction: { _ in })
        }
        .frame(width: 960, height: 400)
        .clipped()
        .environment(\.themeColors, theme)
    }

    /// Model rows grouped by route under section headers, with readiness and plan usage in a status chip, one row per tone, the current model marked and its description on a second line. The setup row has a chip too; the ungrouped long path row keeps its file name inline and has no header.
    static func pickerModelRowsPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = PickerState()
        let active: UInt8 = 0x08
        let tail = "1000k ctx · thinking medium · tools, images, streaming"
        let claude = "Claude (subscription)"
        let rows: [Wire.PickerItem] = [
            Wire.PickerItem(iconColor: 0x98BE65, flags: 0, label: "\u{f0e7}picker_item_row_test.exs", description: "test/minga_editor/render_model/ui/picker/agent_model_source/description_overflow/picker_item_row_test.exs", annotation: "", matchPositions: [], activationID: 9),
            Wire.PickerItem(iconColor: 0, flags: active, label: "Claude Opus 4", description: "Claude Max · 5h limit resets 3:59 PM · \(tail)", annotation: "★ favorite", matchPositions: [], activationID: 1, status: "Ready · 45%", statusTone: .ready, group: claude),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Claude Sonnet 4", description: "Claude Max · 5h limit resets 3:40 PM · \(tail)", annotation: "", matchPositions: [], activationID: 2, status: "Ready · 82%", statusTone: .warn, group: claude),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Claude Opus 4.1", description: "Claude Max · 5h limit resets Sun 12:32 AM · \(tail)", annotation: "", matchPositions: [], activationID: 3, status: "Limit reached", statusTone: .error, group: claude),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Claude Haiku 4", description: "Claude Max · checking plan usage · 200k ctx · thinking fixed", annotation: "", matchPositions: [], activationID: 4, status: "Checking…", statusTone: .checking, group: claude),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Claude Haiku 3.5", description: "Run claude login in a terminal, then reopen /model. · 200k ctx", annotation: "", matchPositions: [], activationID: 5, status: "Unavailable", statusTone: .error, group: claude),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Claude Sonnet 4 (API)", description: "$3/15 per MTok · 200k ctx · thinking medium", annotation: "", matchPositions: [], activationID: 6, status: "Ready", statusTone: .ready, group: "anthropic API"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Fixture Model", description: "200k ctx · thinking off · tools, images, streaming", annotation: "", matchPositions: [], activationID: 7, status: "Not checked", statusTone: .neutral, group: "Fixture Route"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Use Claude subscription", description: "Uses the Claude app login. Minga never sees your login. · Claude Max", annotation: "", matchPositions: [], activationID: 8, status: "Ready", statusTone: .ready, group: "Routes"),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "Connect another provider…", description: "Sign in, manage API keys, or retry the connection.", annotation: "", matchPositions: [], activationID: 10, group: "Connections"),
        ]
        state.update(
            visible: true,
            selectedIndex: 2,
            filteredCount: UInt16(rows.count),
            totalCount: UInt16(rows.count),
            title: "Models and connections",
            query: "",
            hasPreview: false,
            rawItems: rows,
            modePrefix: "",
            activationGeneration: 1
        )

        return ZStack {
            theme.editorBg
            PickerOverlay(state: state, sendAction: { _ in })
        }
        .frame(width: 680, height: 900)
        .clipped()
        .environment(theme)
    }

    /// Mixed 28pt and 48pt rows that overflow the list, with the selection moved to a stacked row near the bottom after the list appears.
    static func pickerMixedScrollPreview() -> some View {
        PickerMixedScrollFixture(theme: PreviewFixtures.theme())
    }

    // MARK: - MinibufferView

    static func minibufferPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = MinibufferState()
        state.update(
            visible: true,
            mode: .command,
            cursorPos: 7,
            prompt: "M-x ",
            input: "org-mod",
            context: "",
            selectedIndex: 0,
            totalCandidates: 23,
            generation: 1,
            rawCandidates: [
                Wire.MinibufferCandidate(id: "org-mode", matchScore: 95, label: "org-mode", description: "Toggle Org major mode", annotation: "SPC m o", matchPositions: [0, 1, 2, 3, 4, 5, 6]),
                Wire.MinibufferCandidate(id: "org-mode-restart", matchScore: 80, label: "org-mode-restart", description: "Restart Org mode parser", annotation: "", matchPositions: [0, 1, 2, 3, 4, 5, 6]),
                Wire.MinibufferCandidate(id: "org-modernize", matchScore: 72, label: "org-modernize", description: "Modernize Org buffer syntax", annotation: "", matchPositions: [0, 1, 2, 3, 4, 5, 6, 8]),
            ]
        )

        return MinibufferView(state: state, sendAction: { _ in })
            .frame(width: 600, height: 140)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - WhichKeyOverlay

    static func whichKeyModel(path: String, crumbs: [Wire.WhichKeyCrumb], count: String, entries: [Wire.WhichKeyEntry]) -> Wire.WhichKey {
        Wire.WhichKey(visible: true, path: path, breadcrumb: crumbs, count: count,
                      hints: [.init(key: "⌫", label: "back"), .init(key: "esc", label: "close")], entries: entries)
    }

    static func whichKeyPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let model = whichKeyModel(path: "SPC", crumbs: [.init(key: "SPC", label: "Leader", path: "SPC")], count: "", entries: [
            .init(kind: 1, key: "a", label: "Agent ›", section: "Core", count: "· 1 needs you", countTone: .needsYou, icon: "agent"),
            .init(kind: 1, key: "s", label: "Search ›", section: "Core", icon: "search"),
            .init(kind: 1, key: "c", label: "Code ›", section: "Core", count: "· 1 error", countTone: .error, icon: "code"),
            .init(kind: 1, key: "f", label: "Files ›", section: "Core", icon: "file"),
            .init(kind: 1, key: "p", label: "Project ›", section: "Core", icon: "file"),
            .init(kind: 1, key: "b", label: "Buffers ›", section: "Workspace", icon: "buffers"),
            .init(kind: 1, key: "w", label: "Windows ›", section: "Workspace", icon: "windows"),
            .init(kind: 1, key: "o", label: "Open ›", section: "Workspace", icon: "open"),
            .init(kind: 1, key: "t", label: "Toggles ›", section: "Workspace", icon: "toggles"),
            .init(kind: 1, key: "m", label: "Filetype ›", section: "Workspace", icon: "code"),
            .init(kind: 0, key: "SPC", label: "Find file in project", section: "Often", icon: "file"),
            .init(kind: 0, key: ",", label: "Switch file", section: "Often", icon: "buffers"),
            .init(kind: 0, key: "/", label: "Search project", section: "Often", icon: "search"),
            .init(kind: 0, key: ":", label: "Execute command", section: "Often", icon: "terminal"),
            .init(kind: 0, key: ";", label: "Eval expression", section: "Often", icon: "spark"),
            .init(kind: 0, key: "1", label: "Pinned 1", section: "Pinned & App", platformKey: "⌘1", icon: "pin"),
            .init(kind: 0, key: "2", label: "Pinned 2", section: "Pinned & App", platformKey: "⌘2", icon: "pin"),
            .init(kind: 0, key: "3", label: "Pinned 3", section: "Pinned & App", platformKey: "⌘3", icon: "pin"),
            .init(kind: 0, key: "4", label: "Pinned 4", section: "Pinned & App", platformKey: "⌘4", icon: "pin"),
            .init(kind: 1, key: "h", label: "Help ›", section: "Pinned & App", icon: "help"),
            .init(kind: 1, key: "q", label: "Quit ›", section: "Pinned & App", icon: "quit"),
        ])
        return WhichKeyOverlay(state: WhichKeyState(model: model))
            .frame(width: 1200, height: 300)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - WhichKeyMinga

    static func whichKeyPagedPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let model = whichKeyModel(
            path: "SPC a",
            crumbs: [.init(key: "SPC", path: "SPC"), .init(key: "a", label: "Agent", path: "SPC a")],
            count: "· 1 \(SpineState.needsYou.word.lowercased())",
            entries: [
                .init(kind: 0, key: "l", label: "Agents", section: "Agents", count: "· 1 \(SpineState.needsYou.word.lowercased())", countTone: .needsYou, icon: "list"),
                .init(kind: 0, key: "t", label: "New background agent", section: "Agents", icon: "spark"),
                .init(kind: 0, key: "i", label: "Inspect subagent", section: "Agents", icon: "search"),
                .init(kind: 0, key: "s", label: "Stop", section: "Agents", platformKey: "⌘.", icon: "stop"),
                .init(kind: 0, key: "n", label: "New agent", section: "Agent", icon: "spark"),
                .init(kind: 0, key: "v", label: "Agent split", section: "Agent", icon: "windows"),
                .init(kind: 0, key: "?", label: "Ask about this", section: "Agent", icon: "help"),
                .init(kind: 0, key: "e", label: "Rewrite selection", section: "Agent", icon: "edit"),
                .init(kind: 1, key: "q", label: "Queue ›", section: "Agent", icon: "queue"),
                .init(kind: 0, key: "r", label: "Review agent changes", section: "Changes", count: "· 2", icon: "check"),
                .init(kind: 0, key: "y", label: "Keep Minga change", section: "Changes", icon: "check"),
                .init(kind: 0, key: "d", label: "Reject Minga change", section: "Changes", icon: "trash"),
                .init(kind: 0, key: "u", label: "Reject all…", section: "Changes", icon: "trash"),
                .init(kind: 1, key: "x", label: "Context ›", section: "More", icon: "copy"),
                .init(kind: 1, key: "S", label: "Agent ›", section: "More", icon: "agent"),
                .init(kind: 0, key: "W", label: "Why this line", section: "More", icon: "help"),
                .init(kind: 0, key: "A", label: "Code autobiography", section: "More", icon: "code"),
                .init(kind: 0, key: "[", label: "Previous", section: "More", icon: "prev"),
                .init(kind: 0, key: "]", label: "Next", section: "More", icon: "next"),
            ])
        return WhichKeyOverlay(state: WhichKeyState(model: model))
            .frame(width: 1200, height: 300)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - SearchToolbar

    static func searchToolbarPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = SearchState()
        state.update(
            active: true,
            matchCount: 12,
            currentIndex: 3,
            flags: 0,
            query: "needle",
            sessionID: 1,
            acknowledgedEditSeq: 0
        )

        return SearchToolbar(searchState: state, sendAction: { _ in })
            .frame(width: 800, height: 40)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - HoverPopupOverlay

    static func hoverPopupPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = PopoverCardState(surface: .hover)
        state.update(Wire.PopoverCard(
            surface: .hover, offer: 1, placement: .anchoredAbove, sizeHint: .medium,
            anchorRow: 8, anchorCol: 4, flags: [.selectableText, .protectCaret, .noShadow],
            blocks: [
                Wire.PopoverBlock(kind: .heading, level: 2, spans: [
                    Wire.PopoverSpan(flags: [.bold], text: "Buffer.open/1"),
                ]),
                Wire.PopoverBlock(kind: .empty),
                Wire.PopoverBlock(kind: .paragraph, text: "Opens a file from disk and returns a managed buffer process."),
                Wire.PopoverBlock(kind: .paragraph, text: "The buffer is registered under the given path and will be reused"),
                Wire.PopoverBlock(kind: .paragraph, text: "on subsequent calls with the same path."),
                Wire.PopoverBlock(kind: .empty),
                Wire.PopoverBlock(kind: .codeHeader, label: "elixir"),
                Wire.PopoverBlock(kind: .code, spans: [
                    Wire.PopoverSpan(tone: .syntaxKeyword, flags: [.bold, .monospace], text: "@spec "),
                    Wire.PopoverSpan(tone: .syntaxFunction, flags: [.monospace], text: "open"),
                    Wire.PopoverSpan(tone: .syntaxPunctuation, flags: [.monospace], text: "("),
                    Wire.PopoverSpan(tone: .syntaxType, flags: [.monospace], text: "String.t()"),
                    Wire.PopoverSpan(tone: .syntaxPunctuation, flags: [.monospace], text: ") :: "),
                    Wire.PopoverSpan(tone: .syntaxType, flags: [.monospace], text: "{:ok, pid()}"),
                ]),
                Wire.PopoverBlock(kind: .empty),
                Wire.PopoverBlock(kind: .blockquote, spans: [
                    Wire.PopoverSpan(tone: .muted, flags: [.italic], text: "Since: v0.4.0"),
                ]),
            ]
        ))

        return PopoverCardView(card: state.card, scrollState: state, sendAction: { _ in })
            .frame(width: 500, height: 300)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - SignatureHelpOverlay

    static func signatureHelpPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = PopoverCardState(surface: .signatureHelp)
        state.update(Wire.PopoverCard(
            surface: .signatureHelp, offer: 1, placement: .anchoredAbove, sizeHint: .large,
            anchorRow: 8, anchorCol: 6, flags: [.protectCaret, .occludePointer],
            title: "GenServer.start_link(module, init_arg, options)",
            subtitle: "Argument 2 · init_arg",
            blocks: [
                Wire.PopoverBlock(kind: .paragraph, flags: [.compactHide], text: "The argument passed to init/1."),
                Wire.PopoverBlock(kind: .paragraph, flags: [.compactHide], text: "Starts a GenServer process linked to the current process."),
            ]
        ))

        return PopoverCardView(card: state.card, scrollState: state)
            .frame(width: 500, height: 200)
            .background(theme.editorBg)
            .environment(theme)
    }

    // MARK: - LatencyHUDOverlay

    static func latencyHUDPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = LatencyHUDState(environment: ["MINGA_LATENCY_HUD": "1"])
        state.stats = LatencyRecorder.Stats(
            apply: .init(count: 128, p50Micros: 812, p95Micros: 1_200),
            present: .init(count: 120, p50Micros: 2_450, p95Micros: 5_100),
            submittedCount: 120,
            discardCounts: [.superseded: 8]
        )

        return LatencyHUDOverlay(state: state)
            .frame(width: 520, height: 120)
            .background(theme.editorBg)
            .environment(theme)
    }

    static func latencyHUDEmptyPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = LatencyHUDState(environment: ["MINGA_LATENCY_HUD": "1"])

        return LatencyHUDOverlay(state: state)
            .frame(width: 520, height: 120)
            .background(theme.editorBg)
            .environment(theme)
    }
}

/// Owns its picker state across body re-evaluation so the post-appearance selection change drives the overlay's real scroll-to-selection path.
private struct PickerMixedScrollFixture: View {
    let theme: ThemeColors
    @State private var state = Self.initialState()

    private static let rows: [Wire.PickerItem] = (0..<16).map { index in
        if index.isMultiple(of: 2) {
            return Wire.PickerItem(iconColor: 0, flags: 0, label: "Model \(index)", description: "Claude (subscription) · Claude Max · 5h limit resets 2:50 PM", annotation: "", matchPositions: [], activationID: UInt32(index + 1), status: "Ready · \(index * 5)%", statusTone: .ready)
        }
        return Wire.PickerItem(iconColor: 0x98BE65, flags: 0, label: "\u{f0e7}file_\(index).ex", description: "lib/minga_editor/render_model/ui/picker/file_\(index).ex", annotation: "", matchPositions: [], activationID: UInt32(index + 1))
    }

    var body: some View {
        ZStack {
            theme.editorBg
            PickerOverlay(state: state, sendAction: { _ in })
        }
        .frame(width: 680, height: 600)
        .clipped()
        .environment(theme)
        .task {
            // Change the selection after the list exists, as a keypress would.
            try? await Task.sleep(for: .milliseconds(50))
            Self.show(14, in: state)
        }
    }

    private static func initialState() -> PickerState {
        let state = PickerState()
        show(0, in: state)
        return state
    }

    private static func show(_ selected: UInt16, in state: PickerState) {
        state.update(visible: true, selectedIndex: selected, filteredCount: 16, totalCount: 16, title: "Mixed Rows", query: "", hasPreview: false, rawItems: rows, activationGeneration: 1)
    }
}
