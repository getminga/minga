/// Container for stable protocol-backed GUI state and focused publication inputs.
import Foundation
import MingaProtocol
import Observation

@Observable
fileprivate final class GUIThemeBacking {
    var current = ThemeColors()
}

/// A committed editor window as the chrome in this module reads it. MingaCore's `CommittedWindow` reads it from the shared Rust core.
nonisolated public protocol PaneWindowContent: AnyObject, Sendable {
    /// Identity of this committed state of the window, kept across frames that do not change it.
    var renderIdentity: UUID { get }
    var windowId: UInt16 { get }
    var paneGeometry: GUIPaneGeometry? { get }
    var scrollLeft: UInt16 { get }
    var fileIdentity: GUIFileIdentity? { get }
    var cursorVisible: Bool { get }
    var cursorRow: UInt16 { get }
    var cursorCol: UInt16 { get }
    var searchMatches: [GUISearchMatch] { get }
    var selection: GUISelectionOverlay? { get }
    /// Visible rank of the committed origin.
    var presentationRowOrigin: Int { get }
    /// Visible rank of store row `storeIndex`, or nil when a closed fold hides it.
    func visibleRank(ofStoreIndex storeIndex: Int) -> Int?
    /// The buffer line of the row drawn at `presentationRow`.
    func bufferLine(atPresentationRow presentationRow: Int) -> UInt32?
    /// The rows a run of visible ranks shows, in visible order.
    func paneRows(visibleRanks ranks: Range<Int>) -> [PaneRow]
}

/// One row of a pane as the chrome reads it.
nonisolated public struct PaneRow: Sendable {
    public let bufLine: UInt32
    /// Source lines the row stands for; 0 for a wrap continuation, virtual line or block row.
    public let sourceLineCount: Int
    public let text: String

    public init(bufLine: UInt32, sourceLineCount: Int, text: String) {
        self.bufLine = bufLine
        self.sourceLineCount = sourceLineCount
        self.text = text
    }
}

@Observable
fileprivate final class GUIWindowContentBacking {
    var current: [UInt16: any PaneWindowContent]

    init(_ current: [UInt16: any PaneWindowContent]) {
        self.current = current
    }
}

@Observable
public final class GUIState {
    @ObservationIgnored private let themeBacking = GUIThemeBacking()
    @ObservationIgnored private let windowContentBacking: GUIWindowContentBacking

    public let presentationMetrics = GUIFramePresentationMetrics()

    /// The focused file named by the most recent accepted editor snapshot.
    public private(set) var focusedFileIdentity: GUIFileIdentity?

    /// Publishes an identity change without invalidating chrome on cursor and scroll frames.
    @discardableResult
    public func presentFocusedFile(_ identity: GUIFileIdentity?) -> Bool {
        guard focusedFileIdentity != identity else { return false }
        focusedFileIdentity = identity
        return true
    }

    public init(windowContents: [UInt16: any PaneWindowContent] = [:]) {
        windowContentBacking = GUIWindowContentBacking(windowContents)
        localPresentationStore = LocalPresentationStore()
        fileTreeState = FileTreeState(localPresentationStore: localPresentationStore)
        completionState = CompletionState(localPresentationStore: localPresentationStore)
        pickerState = PickerState(localPresentationStore: localPresentationStore)
    }

    /// Labelled split buffer pane headers published only when pane identity/rect/icon/review changes.
    public let splitPaneHeaderState = SplitPaneHeaderState()

    /// Stable shell-scoped input created and owned by this GUI state.
    @ObservationIgnored public lazy private(set) var shellInput: ShellHostInput = ShellHostInput(
        theme: themeBacking,
        emptyStateState: emptyStateState,
        fileTreeState: fileTreeState,
        observatoryListState: observatoryListState,
        extensionSidebarsState: extensionSidebarsState,
        statusBarState: statusBarState, feedbackState: feedbackState,
        mcpStatusCardState: mcpStatusCardState,
        agentChatState: agentChatState, outputDrawerState: outputDrawerState,
        minibufferState: minibufferState,
        editTimelineListState: editTimelineListState, extensionPanelsState: extensionPanelsState,
        searchState: searchState, tasksDrawerState: tasksDrawerState,
        diagnosticsDrawerState: diagnosticsDrawerState, quickfixDrawerState: quickfixDrawerState,
        installOutputDrawerState: installOutputDrawerState,
        snapshotDrawerState: snapshotDrawerState,
        pickerState: pickerState
    )

    /// Stable editor-scoped input created and owned by this GUI state.
    @ObservationIgnored public lazy private(set) var editorInput = EditorHostInput(
        theme: themeBacking, windows: windowContentBacking,
        splitPaneHeaderState: splitPaneHeaderState,
        taskReviewPaneState: taskReviewPaneState,
        statusBarState: statusBarState, agentChatState: agentChatState,
        agentQueueState: agentQueueState,
        agentHelpState: agentHelpState,
        subagentPeekState: subagentPeekState,
        conversationDropState: conversationDropState,
        assetThumbnailCache: assetThumbnailCache,
        emptyStateState: emptyStateState, extensionPanelsState: extensionPanelsState,
        editTimelineListState: editTimelineListState
    )

    /// Stable editor-overlay-scoped input created and owned by this GUI state.
    @ObservationIgnored public lazy private(set) var editorOverlayInput = EditorOverlayHostInput(
        theme: themeBacking, windows: windowContentBacking,
        completionState: completionState, hoverCardState: hoverCardState,
        signatureHelpCardState: signatureHelpCardState, extensionOverlayState: extensionOverlayState
    )

    /// Stable window-overlay-scoped input created and owned by this GUI state.
    @ObservationIgnored public lazy private(set) var windowOverlayInput = WindowOverlayHostInput(
        theme: themeBacking, notificationCenterState: notificationCenterState,
        whichKeyState: whichKeyState, pickerState: pickerState,
        outputDrawerState: outputDrawerState, floatPopupCardState: floatPopupCardState,
        extensionPanelsState: extensionPanelsState,
        frontendExtensions: frontendExtensions, protocolErrorState: protocolErrorState,
        latencyHUDState: latencyHUDState, resyncState: resyncState,
        newProjectModalState: newProjectModalState,
        onboardingState: onboardingState
    )

    /// Current theme reference. Replacement is published through all four domains.
    public var themeColors: ThemeColors { themeBacking.current }

    /// Builds and installs a complete theme value without mutating the observed prior instance.
    public func replaceTheme(slots: [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)]) {
        let replacement = ThemeColors()
        replacement.applySlots(slots)
        themeBacking.current = replacement
    }

    /// Clears BEAM-owned chrome and editor projections before a replacement connection starts.
    public func resetProtocolConnection() {
        themeBacking.current = ThemeColors()
        windowContentBacking.current = [:]
        taskReviewPaneState.publish([])
        splitPaneHeaderState.publish([])
        presentFocusedFile(nil)
        settingsState.replaceConnection()
        notificationCenterState.update(rawNotifications: [])
        emptyStateState.hide()
        newProjectModalState.hide()
        onboardingState.hide()
        fileTreeState.hide()
        observatoryListState.hide()
        extensionSidebarsState.hideAll()
        completionState.hide()
        whichKeyState.hide()
        statusBarState.resetProtocolConnection()
        feedbackState.cancel()
        pickerState.hide()
        actMenuState.update(nil)
        agentChatState.hide()
        agentChatState.publishConversationPaneGeometry(nil)
        agentQueueState.update(nil)
        agentHelpState.hide()
        subagentPeekState.resetProtocolConnection()
        outputDrawerState.hide()
        minibufferState.hide()
        hoverCardState.hide()
        signatureHelpCardState.hide()
        floatPopupCardState.hide()
        mcpStatusCardState.hide()
        editTimelineListState.hide()
        tasksDrawerState.hide()
        diagnosticsDrawerState.hide()
        quickfixDrawerState.hide()
        installOutputDrawerState.hide()
        snapshotDrawerState.hide()
        extensionOverlayState.update([])
        extensionPanelsState.hideAll()
        searchState.reset()
        protocolErrorState.resetConnection()
        resyncState.clear()
    }

    /// Native settings panel state.
    public let settingsState = SettingsState()

    /// Bottom-right editor notification center state.
    public let notificationCenterState = NotificationCenterState()

    /// Tab bar state.

    /// Launchpad empty state (0xA5), shown when zero buffers are open.
    public let emptyStateState = EmptyStateState()

    /// Window-level `New project` modal (0xBD), rendered above any surface.
    public let newProjectModalState = NewProjectModalState()

    /// `Servus.` onboarding wizard (0xBE).
    public let onboardingState = OnboardingState()

    /// Workspace header and active-workspace file tab state.

    /// Rich sidebar payload state.
    public let localPresentationStore: LocalPresentationStore
    public let fileTreeState: FileTreeState
    public let observatoryListState = StructuredListState(surface: .observatory)
    public let extensionSidebarsState = StructuredListCollectionState(surface: .extensionSidebar)

    /// Completion popup state.
    public let completionState: CompletionState

    /// Which-key popup state.
    public let whichKeyState = WhichKeyState()

    /// The leader keymap the macOS menu bar mirrors.
    public let menuBarState = MenuBarState()

    /// Read-only keyboard owner and frontend-local text lease mirror.
    public let focusOwnerState = FocusOwnerState()

    /// Status bar state.
    public let statusBarState = StatusBarState()

    /// Action feedback state (delay-then-show spinner, hold floor).
    public let feedbackState = FeedbackState()

    /// Picker (command palette) state.
    public let pickerState: PickerState

    /// The frame-committed shared Act menu.
    public let actMenuState = ActMenuState()

    /// Agent chat state.
    public let agentChatState = AgentChatState()

    /// Agent queued inputs, published independently of the transcript and composer.
    public let agentQueueState = AgentQueueState()

    /// Frontend-local drag feedback over the agent conversation; the editor view writes it during a drag.
    public let conversationDropState = ConversationDropState()

    /// Content-addressed in-memory image thumbnail cache for composer, transcript, and queue capsules (#5298, #5299).
    public let assetThumbnailCache = AssetThumbnailCache()

    /// Independent Agent Help state (0xAB).
    public let agentHelpState = AgentHelpState()

    public let subagentPeekState = SubagentPeekState()

    /// Structured Messages or Warnings drawer (`gui_structured_list`, surface 2).
    public let outputDrawerState = StructuredListState(surface: .output)

    /// Native minibuffer state (0x7F).
    public let minibufferState = MinibufferState()

    /// Hover popover card state (`gui_popover_card`, surface 128).
    public let hoverCardState = PopoverCardState(surface: .hover)

    /// Signature help popover card state (`gui_popover_card`, surface 129).
    public let signatureHelpCardState = PopoverCardState(surface: .signatureHelp)

    /// Float popup popover card state (`gui_popover_card`, surface 130).
    public let floatPopupCardState = PopoverCardState(surface: .floatPopup)

    /// Anchored MCP status popover card state (`gui_popover_card`, surface 132).
    public let mcpStatusCardState = PopoverCardState(surface: .mcpStatus)

    /// Edit timeline scrubber state.
    public let editTimelineListState = StructuredListState(surface: .editTimeline)

    /// The tasks drawer (`*minga-tasks*`, gui_tasks_drawer 0xAC).
    public let tasksDrawerState = TasksDrawerState()
    public let taskReviewPaneState = TaskReviewPaneState()

    /// The Diagnostics drawer's committed offer and resident rows.
    public let diagnosticsDrawerState = StructuredListState(surface: .diagnostics)

    /// The quickfix drawer's committed list and resident rows.
    public let quickfixDrawerState = StructuredListState(surface: .quickfix)

    /// The Show output drawer's committed run and resident lines (`gui_structured_list`, surface 3).
    public let installOutputDrawerState = StructuredListState(surface: .installOutput)

    public let snapshotDrawerState = StructuredListState(surface: .snapshotDrawer)

    /// Extension overlay state (0x9C).
    public let extensionOverlayState = ExtensionOverlayState()

    /// Extension panel popover cards (`gui_popover_card`, surface 131).
    public let extensionPanelsState = PopoverCardCollectionState(surface: .extensionPanel)

    /// Frontend extension runtime registry for extension-owned decoders and views.
    public let frontendExtensions = FrontendExtensionRuntimeRegistry()

    /// Search toolbar state (0x9E).
    public let searchState = SearchState()

    /// Blocking protocol_error state (0x18). Set when the BEAM rejects this
    /// frontend's handshake protocol_version; drives a full-window error overlay
    /// so a version-mismatched frontend shows an explicit reason instead of a
    /// blank screen (ticket #2237).
    public let protocolErrorState = ProtocolErrorState()

    /// Keystroke-to-present latency HUD state (ticket #2215). Client-local debug
    /// overlay; boots visible when MINGA_LATENCY_HUD=1, toggled from the View menu.
    public let latencyHUDState = LatencyHUDState()

    /// Pending frame-transaction resync hint (#2219 child D). Raised by
    /// CommandDispatcher when a frame is invalidated and a keyframe is requested;
    /// cleared on the next clean commit. Ephemeral: it lives between commits and
    /// never routes through staging.
    public let resyncState = ResyncState()

    /// The committed editor windows, keyed by windowId, as the last published frame left them.
    public var windowContents: [UInt16: any PaneWindowContent] {
        get { windowContentBacking.current }
        set { windowContentBacking.current = newValue }
    }
}

/// Stable explicit references used only by shell consumers.
public final class ShellHostInput {
    fileprivate let theme: GUIThemeBacking
    public let emptyStateState: EmptyStateState
    public let fileTreeState: FileTreeState
    public let observatoryListState: StructuredListState
    public let extensionSidebarsState: StructuredListCollectionState
    public let statusBarState: StatusBarState
    public let feedbackState: FeedbackState
    public let mcpStatusCardState: PopoverCardState
    public let agentChatState: AgentChatState
    public let outputDrawerState: StructuredListState
    public let minibufferState: MinibufferState
    public let editTimelineListState: StructuredListState
    public let extensionPanelsState: PopoverCardCollectionState
    public let searchState: SearchState
    public let tasksDrawerState: TasksDrawerState
    public let diagnosticsDrawerState: StructuredListState
    public let quickfixDrawerState: StructuredListState
    public let installOutputDrawerState: StructuredListState
    public let snapshotDrawerState: StructuredListState
    public let pickerState: PickerState

    public var currentTheme: ThemeColors { theme.current }

    /// Derives the active leading sidebar directly from committed surfaces (replacing `gui_sidebars` 0x9F).
    public var activeSidebarSlot: ActiveSidebarSlot? {
        if let focusedExt = extensionSidebarsState.orderedStates.first(where: { $0.list.offer != 0 && $0.list.focused }) {
            return .structuredList(focusedExt)
        }
        if observatoryListState.list.offer != 0 && observatoryListState.list.focused {
            return .structuredList(observatoryListState)
        }
        if fileTreeState.visible && fileTreeState.focused {
            return .fileTree
        }
        if let activeExt = extensionSidebarsState.activeState, activeExt.list.offer != 0 {
            return .structuredList(activeExt)
        }
        if observatoryListState.list.offer != 0 {
            return .structuredList(observatoryListState)
        }
        if fileTreeState.visible {
            return .fileTree
        }
        return nil
    }

    fileprivate init(
        theme: GUIThemeBacking,
        emptyStateState: EmptyStateState,
        fileTreeState: FileTreeState,
        observatoryListState: StructuredListState,
        extensionSidebarsState: StructuredListCollectionState,
        statusBarState: StatusBarState, feedbackState: FeedbackState,
        mcpStatusCardState: PopoverCardState,
        agentChatState: AgentChatState, outputDrawerState: StructuredListState,
        minibufferState: MinibufferState,
        editTimelineListState: StructuredListState, extensionPanelsState: PopoverCardCollectionState,
        searchState: SearchState, tasksDrawerState: TasksDrawerState,
        diagnosticsDrawerState: StructuredListState, quickfixDrawerState: StructuredListState,
        installOutputDrawerState: StructuredListState,
        snapshotDrawerState: StructuredListState,
        pickerState: PickerState
    ) {
        self.theme = theme
        self.emptyStateState = emptyStateState
        self.fileTreeState = fileTreeState
        self.observatoryListState = observatoryListState
        self.extensionSidebarsState = extensionSidebarsState
        self.statusBarState = statusBarState
        self.feedbackState = feedbackState
        self.mcpStatusCardState = mcpStatusCardState
        self.agentChatState = agentChatState
        self.outputDrawerState = outputDrawerState
        self.minibufferState = minibufferState
        self.editTimelineListState = editTimelineListState
        self.extensionPanelsState = extensionPanelsState
        self.searchState = searchState
        self.tasksDrawerState = tasksDrawerState
        self.diagnosticsDrawerState = diagnosticsDrawerState
        self.quickfixDrawerState = quickfixDrawerState
        self.installOutputDrawerState = installOutputDrawerState
        self.snapshotDrawerState = snapshotDrawerState
        self.pickerState = pickerState
    }
}

/// Committed metadata for one split file pane header (file identity, Devicon, and review position).
public struct SplitPaneHeaderEntry: Identifiable, Equatable, Sendable {
    public let id: UInt16
    public let generation: UInt64
    public let totalRect: GUICellRect
    public let fileIdentity: GUIFileIdentity
    public let fileIcon: GUIFileIcon?
    public let reviewSource: GUIReviewSource?

    public init(id: UInt16, generation: UInt64, totalRect: GUICellRect,
                fileIdentity: GUIFileIdentity, fileIcon: GUIFileIcon? = nil,
                reviewSource: GUIReviewSource? = nil) {
        self.id = id
        self.generation = generation
        self.totalRect = totalRect
        self.fileIdentity = fileIdentity
        self.fileIcon = fileIcon
        self.reviewSource = reviewSource
    }
}

/// Observable list of labelled split buffer pane headers, isolated from cursor/scroll invalidation.
@Observable
public final class SplitPaneHeaderState {
    public private(set) var headers: [SplitPaneHeaderEntry] = []

    public init() {}

    public func publish(_ next: [SplitPaneHeaderEntry]) {
        if headers != next { headers = next }
    }
}

/// Stable explicit references used only by the resident editor surface.
public final class EditorHostInput {
    fileprivate let theme: GUIThemeBacking
    fileprivate let windows: GUIWindowContentBacking
    public let splitPaneHeaderState: SplitPaneHeaderState
    public let taskReviewPaneState: TaskReviewPaneState
    public let statusBarState: StatusBarState
    public let agentChatState: AgentChatState
    public let agentQueueState: AgentQueueState
    public let agentHelpState: AgentHelpState
    public let subagentPeekState: SubagentPeekState
    public let conversationDropState: ConversationDropState
    public let assetThumbnailCache: AssetThumbnailCache
    public let emptyStateState: EmptyStateState
    public let extensionPanelsState: PopoverCardCollectionState
    public let editTimelineListState: StructuredListState

    public var currentTheme: ThemeColors { theme.current }
    public var currentWindowContents: [UInt16: any PaneWindowContent] { windows.current }
    public func windowContent(for windowID: UInt16) -> (any PaneWindowContent)? { windows.current[windowID] }

    fileprivate init(
        theme: GUIThemeBacking, windows: GUIWindowContentBacking,
        splitPaneHeaderState: SplitPaneHeaderState,
        taskReviewPaneState: TaskReviewPaneState,
        statusBarState: StatusBarState, agentChatState: AgentChatState,
        agentQueueState: AgentQueueState, agentHelpState: AgentHelpState,
        subagentPeekState: SubagentPeekState, conversationDropState: ConversationDropState,
        assetThumbnailCache: AssetThumbnailCache,
        emptyStateState: EmptyStateState, extensionPanelsState: PopoverCardCollectionState,
        editTimelineListState: StructuredListState
    ) {
        self.theme = theme
        self.windows = windows
        self.splitPaneHeaderState = splitPaneHeaderState
        self.taskReviewPaneState = taskReviewPaneState
        self.statusBarState = statusBarState
        self.agentChatState = agentChatState
        self.agentQueueState = agentQueueState
        self.agentHelpState = agentHelpState
        self.subagentPeekState = subagentPeekState
        self.conversationDropState = conversationDropState
        self.assetThumbnailCache = assetThumbnailCache
        self.emptyStateState = emptyStateState
        self.extensionPanelsState = extensionPanelsState
        self.editTimelineListState = editTimelineListState
    }
}

/// Stable explicit references used only by editor-anchored overlays.
public final class EditorOverlayHostInput {
    fileprivate let theme: GUIThemeBacking
    fileprivate let windows: GUIWindowContentBacking
    public let completionState: CompletionState
    public let hoverCardState: PopoverCardState
    public let signatureHelpCardState: PopoverCardState
    public let extensionOverlayState: ExtensionOverlayState

    public var currentTheme: ThemeColors { theme.current }
    public func windowContent(for windowID: UInt16) -> (any PaneWindowContent)? { windows.current[windowID] }

    fileprivate init(
        theme: GUIThemeBacking, windows: GUIWindowContentBacking,
        completionState: CompletionState, hoverCardState: PopoverCardState,
        signatureHelpCardState: PopoverCardState, extensionOverlayState: ExtensionOverlayState
    ) {
        self.theme = theme
        self.windows = windows
        self.completionState = completionState
        self.hoverCardState = hoverCardState
        self.signatureHelpCardState = signatureHelpCardState
        self.extensionOverlayState = extensionOverlayState
    }
}

/// Stable explicit references used only by whole-window overlays.
public final class WindowOverlayHostInput {
    fileprivate let theme: GUIThemeBacking
    public let notificationCenterState: NotificationCenterState
    public let whichKeyState: WhichKeyState
    public let pickerState: PickerState
    public let outputDrawerState: StructuredListState
    public let floatPopupCardState: PopoverCardState
    public let extensionPanelsState: PopoverCardCollectionState
    public let frontendExtensions: FrontendExtensionRuntimeRegistry
    public let protocolErrorState: ProtocolErrorState
    public let latencyHUDState: LatencyHUDState
    public let resyncState: ResyncState
    public let newProjectModalState: NewProjectModalState
    public let onboardingState: OnboardingState

    public var currentTheme: ThemeColors { theme.current }

    fileprivate init(
        theme: GUIThemeBacking, notificationCenterState: NotificationCenterState,
        whichKeyState: WhichKeyState, pickerState: PickerState,
        outputDrawerState: StructuredListState, floatPopupCardState: PopoverCardState,
        extensionPanelsState: PopoverCardCollectionState,
        frontendExtensions: FrontendExtensionRuntimeRegistry,
        protocolErrorState: ProtocolErrorState, latencyHUDState: LatencyHUDState,
        resyncState: ResyncState, newProjectModalState: NewProjectModalState,
        onboardingState: OnboardingState
    ) {
        self.theme = theme
        self.notificationCenterState = notificationCenterState
        self.whichKeyState = whichKeyState
        self.pickerState = pickerState
        self.outputDrawerState = outputDrawerState
        self.floatPopupCardState = floatPopupCardState
        self.extensionPanelsState = extensionPanelsState
        self.frontendExtensions = frontendExtensions
        self.protocolErrorState = protocolErrorState
        self.latencyHUDState = latencyHUDState
        self.resyncState = resyncState
        self.newProjectModalState = newProjectModalState
        self.onboardingState = onboardingState
    }
}
