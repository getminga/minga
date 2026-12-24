import MingaUI
import MingaProtocol
import SwiftUI

/// Additional visual evidence for chrome that is not visible in the original shell fixtures.
/// CI installs this identical preview-only file in the base checkout too. Do not use
/// ChromeTokens here: the fixture must compile against the pre-migration views.
@MainActor
extension PreviewRegistry {
    static func migrationExtensionOverlayPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = ExtensionOverlayState()
        state.update([
            Wire.ExtensionOverlayEntry(
                extensionName: "review", overlayID: "cursor-label", windowID: 1,
                row: 3, col: 12, shape: 1, colorR: 0x51, colorG: 0xAF, colorB: 0xEF,
                opacity: 220, content: "Alice"
            ),
            Wire.ExtensionOverlayEntry(
                extensionName: "review", overlayID: "annotation", windowID: 1,
                row: 6, col: 28, shape: 2, colorR: 0x98, colorG: 0xBE, colorB: 0x65,
                opacity: 220, content: "3 references"
            )
        ])
        return ExtensionOverlayView(
            overlayState: state, windowID: 1, cellWidth: 8, cellHeight: 18,
            contentOrigin: CGPoint(x: 20, y: 20), firstColumn: 0, columnCount: 60, rowCount: 12
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.editorBg)
        .environment(theme)
    }

    static func migrationExtensionPanelPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let card = Wire.PopoverCard(
            surface: .extensionPanel, cardID: 1, offer: 1,
            placement: .dockRight, sizeHint: .medium, extentKind: .percent, extentValue: 30,
            title: "Extension overview", subtitle: "review",
            blocks: [
                Wire.PopoverBlock(kind: .paragraph, text: "The frontend renders extension-owned semantic content."),
                Wire.PopoverBlock(kind: .tableHeader, cells: ["Surface", "Status"]),
                Wire.PopoverBlock(kind: .tableRow, cells: ["Sidebar", "Ready"]),
                Wire.PopoverBlock(kind: .tableRow, flags: [.selected], cells: ["Overlay", "Review"]),
                Wire.PopoverBlock(kind: .keyValue, label: "Workspace", text: "minga"),
                Wire.PopoverBlock(kind: .keyValue, label: "Files", text: "3 changed"),
                Wire.PopoverBlock(kind: .rule),
                Wire.PopoverBlock(kind: .progress, value: 6500, label: "Review progress", text: "65%"),
                Wire.PopoverBlock(kind: .treeRow, flags: [.expandable, .expanded], level: 0, label: "Sources"),
                Wire.PopoverBlock(kind: .treeRow, flags: [.expandable, .expanded], level: 1, label: "Views"),
                Wire.PopoverBlock(kind: .treeRow, level: 2, label: "Chrome.swift"),
            ]
        )
        return PopoverCardView(card: card)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(theme.editorBg)
            .environment(theme)
            .preferredColorScheme(.dark)
    }

    static func migrationFloatPopupPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let card = Wire.PopoverCard(
            surface: .floatPopup, offer: 1, placement: .floating, sizeHint: .large,
            extentKind: .lines, extentValue: 14,
            flags: [.selectableText, .dismissOnOutsideClick],
            title: "Workspace help",
            blocks: [
                "SPC p  Project commands",
                "SPC b  Switch buffer",
                "SPC w  Window commands",
                "",
                "Float popups retain editor-cell-derived bounds."
            ].map { Wire.PopoverBlock(kind: .paragraph, text: $0) }
        )
        return PopoverCardView(card: card, maxWidth: 54 * 8, maxHeight: 14 * 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.editorBg)
            .environment(theme)
    }

    static func migrationProtocolErrorPreview() -> some View {
        let state = ProtocolErrorState()
        state.present(message: "The editor and frontend protocol versions differ. Restart both processes to continue.")
        return ProtocolErrorOverlay(state: state)
            .environment(PreviewFixtures.theme())
    }

    static func migrationResyncPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = ResyncState()
        state.markPending(lastGoodFrameSeq: 12, generation: 2, rejection: "waiting for a complete frame")
        return ResyncOverlay(state: state)
            .background(theme.editorBg)
            .environment(theme)
    }

    static func migrationTimelineFilesPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = StructuredListState(surface: .editTimeline)
        state.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 1,
            focused: false,
            flags: [],
            status: .ready,
            selectedID: 0,
            currentID: 1,
            title: "Edit Timeline",
            hints: [],
            controls: [Wire.StructuredListControl(kind: .toolbar, label: "All Changes", actionID: "browse_files", accessibilityLabel: "Search all Agent changed files", tone: .accent)],
            empty: nil,
            rows: [
                Wire.StructuredListRow(id: 1, tone: .accent, flags: [.actionable, .titleTruncateHead], title: "Sources/Chrome.swift", subtitle: "Review", meta: "3 +18/-7"),
                Wire.StructuredListRow(id: 2, tone: .muted, flags: [.actionable, .titleTruncateHead], title: "Tests/ChromeTests.swift", subtitle: "Review", meta: "2 +24/-0"),
            ]
        ))
        return VStack(spacing: 0) {
            StructuredListView(state: state, sendAction: { _ in }, availableHeight: 24)
            Spacer(minLength: 0)
        }
        .background(theme.editorBg)
        .environment(theme)
    }

    static func migrationTimelineTrackPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = StructuredListState(surface: .editTimeline)
        state.update(Wire.StructuredList(
            surface: .editTimeline,
            placement: Wire.StructuredListPlacement.strip.rawValue,
            offer: 1,
            focused: false,
            flags: [],
            status: .empty,
            selectedID: 0,
            currentID: 0,
            title: "Edit Timeline",
            subtitle: "No changed files",
            hints: [],
            controls: [Wire.StructuredListControl(kind: .toolbar, label: "All Changes", actionID: "browse_files", accessibilityLabel: "Search all Agent changed files", tone: .accent)],
            empty: nil,
            rows: []
        ))
        return VStack(spacing: 0) {
            StructuredListView(state: state, sendAction: { _ in }, availableHeight: 24)
            Spacer(minLength: 0)
        }
        .background(theme.editorBg)
        .environment(theme)
    }

    static func migrationEditorSettingsPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = SettingsState()
        state.isLoading = false
        state.tabWidth = 4
        state.lineNumbers = .relative
        return EditorSettingsView(state: state)
            .background(theme.editorBg)
            .environment(theme)
            .preferredColorScheme(.dark)
    }

    static func migrationKeybindingsSettingsPreview() -> some View {
        let theme = PreviewFixtures.theme()
        let state = SettingsState()
        state.isLoading = false
        state.keybindings = [
            .init(mode: "Normal", key: "SPC f f", command: "find_file", description: "Find a file"),
            .init(mode: "Normal", key: "SPC b b", command: "buffer_picker", description: "Switch buffers"),
            .init(mode: "Insert", key: "Ctrl-n", command: "completion_next", description: "Next completion")
        ]
        return KeybindingsSettingsView(state: state, sendAction: { _ in })
            .background(theme.editorBg)
            .environment(theme)
            .preferredColorScheme(.dark)
    }
}
