import MingaUI
import AppKit
import Foundation

/// Shared policy for preview screenshots and snapshot-fixture layout.
enum PreviewSnapshotPolicy {
    private static let fullShellViews: Set<String> = ["EditorChromeView", "AgentChromeView", "AgentWorkspaceChromeView", "DiagnosticsEditorView", "InsertModeEditorView", "HoverEditorView", "SignatureHelpEditorView"]
    private static let renderedWindowViews = fullShellViews.union([
        "AgentChatView", "AgentChatStreaming", "AgentChatLiveThinking", "AgentChatApproval", "AgentChatApprovalComposerFocused",
        "AgentChatError", "AgentChatCompletion", "AgentChatSummary",
        "AgentChatRollingRail", "AgentChatEmptyQueue", "AgentChatStickyPrompt",
        "AgentChatMarkdownFrappe", "AgentChatMarkdownLatte",
        "AgentChatScratchAstroDark", "AgentChatScratchFrappe", "AgentChatScratchLatte",
        "AgentChatFolderProjectAstroDark", "AgentChatFolderProjectFrappe", "AgentChatFolderProjectLatte",
        "AgentChatSendErrorRecoveryAstroDark", "AgentChatSendErrorRecoveryFrappe", "AgentChatSendErrorRecoveryLatte",
        "AgentChatSendErrorRecoveryPendingAstroDark",
        "AgentChatTimeoutContinueAstroDark", "AgentChatTimeoutContinueFrappe", "AgentChatTimeoutContinueLatte",
        "AgentChatTimeoutContinuePendingAstroDark",
        "AgentChatFolderNarrowAstroDark", "AgentChatFolderNarrowFrappe", "AgentChatFolderNarrowLatte",
        "AgentChatFolderRemoteAstroDark", "AgentChatFolderRemoteFrappe", "AgentChatFolderRemoteLatte",
        "AgentChatFolderLongPathPopoverAstroDark", "AgentChatFolderLongPathPopoverFrappe", "AgentChatFolderLongPathPopoverLatte",
        "AgentChatFolderLongPathNarrowPopoverAstroDark", "AgentChatFolderLongPathNarrowPopoverFrappe", "AgentChatFolderLongPathNarrowPopoverLatte",
        "AgentChatMarkdownTableAstroDark", "AgentChatMarkdownTableFrappe", "AgentChatMarkdownTableLatte",
        "AgentChatRunningCommandsAstroDark", "AgentChatRunningCommandsFrappe", "AgentChatRunningCommandsLatte",
        "AgentChatRunningCommandsNarrowAstroDark", "AgentChatRunningCommandsNarrowFrappe", "AgentChatRunningCommandsNarrowLatte",
        "AgentChatWorkingPlaceholderAstroDark",
        "AgentChatStoppingAstroDark", "AgentChatStoppingFrappe", "AgentChatStoppingLatte"
    ])
    private static let eagerLayoutViews: Set<String> = ["FileTreeView", "FileTreeEmpty", "FileTreeError", "FileTreeDeep", "FileTreeRename"]

    enum CaptureError: Error {
        case unsupportedAgentWidth
        case unexpectedImageSize(actual: CGSize, expected: CGSize)
    }

    /// Only the reviewed workspace widths are supported, not an open matrix: 420 is the narrow window geometry (#3926), and 600 and 900 bracket the sidebar's narrow presentation (#3933).
    static func agentWidth(_ value: String?) throws -> CGFloat {
        switch value {
        case nil, "1200": return 1200
        case "900": return 900
        case "800": return 800
        case "600": return 600
        case "420": return 420
        default: throw CaptureError.unsupportedAgentWidth
        }
    }

    /// Never turn a partial or shadow-padded frame into apparent success by cropping.
    static func validateRenderedSize(actual: CGSize, expected: CGSize) throws {
        guard actual == expected else {
            throw CaptureError.unexpectedImageSize(actual: actual, expected: expected)
        }
    }

    static func size(named name: String) -> CGSize {
        switch name {
        case "AgentChromeView", "AgentWorkspaceChromeView":
            CGSize(width: (try? agentWidth(ProcessInfo.processInfo.environment["PREVIEW_AGENT_WIDTH"])) ?? 1200, height: 704)
        case "EditorChromeView", "InsertModeEditorView", "HoverEditorView", "SignatureHelpEditorView": CGSize(width: 1200, height: 704)
        case "FileTreeView",
             "FileTreeEmpty", "FileTreeError", "FileTreeDeep": CGSize(width: 280, height: 600)
        case "CompletionOverlay": CGSize(width: 400, height: 300)
        case "StatusBarView": CGSize(width: 800, height: 28)
        case "MCPStatusPopover": CGSize(width: 1120, height: 520)
        case "EmptyStateView", "EmptyStateFirstRun": CGSize(width: 900, height: 640)
        case "NotificationCenterView", "NotificationStack": CGSize(width: 800, height: 600)
        case "OutputDrawer", "OutputDrawerEmpty", "OutputDrawerWarnings": CGSize(width: 800, height: 250)
        case "OutputDrawerNarrow": CGSize(width: 180, height: 250)
        case "SettingsView": CGSize(width: 600, height: 480)
        case "ObservatoryView": CGSize(width: 320, height: 640)
        case "AgentChatView", "AgentChatStreaming", "AgentChatLiveThinking", "AgentChatApproval", "AgentChatApprovalComposerFocused", "AgentChatError", "AgentChatCompletion", "AgentChatSummary", "AgentChatRollingRail", "AgentChatEmptyQueue", "AgentChatStickyPrompt", "AgentChatMarkdownFrappe", "AgentChatMarkdownLatte", "AgentChatScratchAstroDark", "AgentChatScratchFrappe", "AgentChatScratchLatte", "AgentChatFolderProjectAstroDark", "AgentChatFolderProjectFrappe", "AgentChatFolderProjectLatte", "AgentChatFolderRemoteAstroDark", "AgentChatFolderRemoteFrappe", "AgentChatFolderRemoteLatte", "AgentChatFolderLongPathPopoverAstroDark", "AgentChatFolderLongPathPopoverFrappe", "AgentChatFolderLongPathPopoverLatte", "AgentChatSendErrorRecoveryAstroDark", "AgentChatSendErrorRecoveryFrappe", "AgentChatSendErrorRecoveryLatte", "AgentChatSendErrorRecoveryPendingAstroDark", "AgentChatTimeoutContinueAstroDark", "AgentChatTimeoutContinueFrappe", "AgentChatTimeoutContinueLatte", "AgentChatTimeoutContinuePendingAstroDark", "AgentChatMarkdownTableAstroDark", "AgentChatMarkdownTableFrappe", "AgentChatMarkdownTableLatte", "AgentChatRunningCommandsAstroDark", "AgentChatRunningCommandsFrappe", "AgentChatRunningCommandsLatte": CGSize(width: 760, height: 600)
        case "AgentChatFolderNarrowAstroDark", "AgentChatFolderNarrowFrappe", "AgentChatFolderNarrowLatte", "AgentChatFolderLongPathNarrowPopoverAstroDark", "AgentChatFolderLongPathNarrowPopoverFrappe", "AgentChatFolderLongPathNarrowPopoverLatte": CGSize(width: 320, height: 600)
        case "AgentChatRunningCommandsNarrowAstroDark", "AgentChatRunningCommandsNarrowFrappe", "AgentChatRunningCommandsNarrowLatte": CGSize(width: 380, height: 360)
        case "AgentChatWorkingPlaceholderAstroDark", "AgentChatStoppingAstroDark", "AgentChatStoppingFrappe", "AgentChatStoppingLatte": CGSize(width: 760, height: 360)
        case "PickerOverlay": CGSize(width: 780, height: 400)
        case "PickerCommands", "PickerCommandsAstroDark", "PickerCommandsLatte": CGSize(width: 960, height: 640)
        case "PickerOptions", "PickerOptionsAstroDark", "PickerOptionsLatte": CGSize(width: 960, height: 480)
        case "PickerSymbols", "PickerCodeActions": CGSize(width: 960, height: 420)
        case "PickerTheme", "PickerSwitchBuffer": CGSize(width: 960, height: 400)
        case "ExtensionsDrawer", "ExtensionsDrawerAstroDark", "ExtensionsDrawerLatte": CGSize(width: 960, height: 320)
        case "ToolsDrawer", "ToolsDrawerAstroDark", "ToolsDrawerLatte": CGSize(width: 960, height: 360)
        case "McpSetupDrawer", "McpSetupDrawerAstroDark", "McpSetupDrawerLatte": CGSize(width: 960, height: 360)
        case "HostsDrawer", "HostsDrawerAstroDark", "HostsDrawerLatte": CGSize(width: 960, height: 320)
        case "ProjectTrustDrawer", "ProjectTrustDrawerAstroDark", "ProjectTrustDrawerLatte": CGSize(width: 960, height: 420)
        case "PickerModelRows": CGSize(width: 680, height: 900)
        case "PickerMixedScroll": CGSize(width: 680, height: 600)
        case "MinibufferView": CGSize(width: 600, height: 140)
        case "WhichKeyOverlay", "WhichKeyPaged": CGSize(width: 520, height: 300)
        case "LatencyHUDOverlay", "LatencyHUDEmpty": CGSize(width: 520, height: 120)
        case "SearchToolbar": CGSize(width: 800, height: 40)
        case "HoverPopupOverlay": CGSize(width: 500, height: 300)
        case "SignatureHelpOverlay": CGSize(width: 500, height: 200)
        case "DiagnosticsEditorView": CGSize(width: 1200, height: 704)
        case "NotificationOverflow": CGSize(width: 800, height: 600)
        case "FileTreeRename": CGSize(width: 280, height: 600)
        // BEGIN chrome migration preview sizes
        case "ExtensionOverlayView": CGSize(width: 520, height: 240)
        case "ExtensionPanelView": CGSize(width: 600, height: 560)
        case "FloatPopupOverlay": CGSize(width: 600, height: 360)
        case "ProtocolErrorOverlay": CGSize(width: 640, height: 400)
        case "ResyncOverlay": CGSize(width: 640, height: 160)
        case "EditTimelineFiles", "EditTimelineTrack": CGSize(width: 900, height: 80)
        case "EditorSettingsView", "KeybindingsSettingsView": CGSize(width: 600, height: 480)
        // END chrome migration preview sizes
        default: CGSize(width: 400, height: 200)
        }
    }

    static func expectedPixelSize(named name: String, scale: CGFloat) -> CGSize {
        let size = size(named: name)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    static func shouldUseRenderedWindowCapture(_ viewName: String) -> Bool {
        renderedWindowViews.contains(viewName)
    }

    static func requiresRenderedWindowCapture(_ viewName: String) -> Bool {
        renderedWindowViews.contains(viewName)
    }

    static func shouldUseEagerLayout(for viewName: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard environment["PREVIEW_EAGER_LAYOUT"] == "1" else { return false }
        return eagerLayoutViews.contains(viewName)
    }

    /// Observes the fixture's normal asynchronous presentation without manufacturing redraw demand.
    @MainActor
    static func waitForPresentation(
        timeout: Duration,
        pollInterval: Duration = .milliseconds(16),
        isPresented: @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !Task.isCancelled {
            if isPresented() { return true }
            guard clock.now < deadline else { return false }
            do {
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: pollInterval)))
            } catch {
                return false
            }
        }
        return false
    }
}
