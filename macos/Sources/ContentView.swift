import AppKit
import SwiftUI
import MingaProtocol

public struct AnchoredOverlayPlacement: Equatable {
    public let offsetY: CGFloat
    public let maxHeight: CGFloat
    public let side: AnchoredOverlaySide

    public var showsAbove: Bool {
        side == .above
    }

    public static func resolve(
        anchorRow: Int,
        cellHeight: CGFloat,
        measuredHeight: CGFloat,
        viewportHeight: CGFloat,
        desiredMaxHeight: CGFloat,
        preferredSide: AnchoredOverlaySide,
        gap: CGFloat,
        bottomInset: CGFloat,
        protectedCaret: CGRect? = nil
    ) -> AnchoredOverlayPlacement {
        var anchorTop = CGFloat(anchorRow) * cellHeight
        var anchorBottom = anchorTop + cellHeight
        var topBoundary: CGFloat = 0
        var bottomBoundary = viewportHeight - bottomInset
        if let caret = protectedCaret {
            if caret.maxY <= anchorTop {
                topBoundary = max(0, caret.maxY)
            } else if caret.minY >= anchorBottom {
                bottomBoundary = min(bottomBoundary, caret.minY)
            } else {
                anchorTop = min(anchorTop, caret.minY)
                anchorBottom = max(anchorBottom, caret.maxY)
            }
        }
        let availableAbove = max(anchorTop - topBoundary - gap, 0)
        let availableBelow = max(bottomBoundary - anchorBottom - gap, 0)
        let candidateHeight = measuredHeight > 0 ? min(measuredHeight, desiredMaxHeight) : desiredMaxHeight
        let side = resolveSide(preferredSide: preferredSide, candidateHeight: candidateHeight, availableAbove: availableAbove, availableBelow: availableBelow)
        let availableOnSide = side == .above ? availableAbove : availableBelow
        let maxHeight = min(desiredMaxHeight, availableOnSide)
        let renderedHeight = min(measuredHeight > 0 ? measuredHeight : maxHeight, maxHeight)
        let offsetY = side == .above ? max(anchorTop - gap - renderedHeight, 0) : anchorBottom + gap

        return AnchoredOverlayPlacement(offsetY: offsetY, maxHeight: maxHeight, side: side)
    }

    public static func offsetX(
        anchorCol: Int,
        cellWidth: CGFloat,
        measuredWidth: CGFloat,
        viewportWidth: CGFloat,
        gutterPad: CGFloat,
        rightInset: CGFloat = 8
    ) -> CGFloat {
        let rawX = CGFloat(anchorCol) * cellWidth + gutterPad
        let maxX = max(viewportWidth - measuredWidth - rightInset, 0)
        return min(rawX, maxX)
    }

    private static func resolveSide(
        preferredSide: AnchoredOverlaySide,
        candidateHeight: CGFloat,
        availableAbove: CGFloat,
        availableBelow: CGFloat
    ) -> AnchoredOverlaySide {
        switch preferredSide {
        case .above:
            if availableAbove >= candidateHeight {
                return .above
            }
            if availableBelow >= candidateHeight {
                return .below
            }
        case .below:
            if availableBelow >= candidateHeight {
                return .below
            }
            if availableAbove >= candidateHeight {
                return .above
            }
        }

        return availableAbove >= availableBelow ? .above : .below
    }
}

enum ContentViewFrameProbePoint: Hashable {
    case shell
    case fileTree
    case editor
    case editorOverlay
    case extensionOverlay
    case windowOverlay
}

struct ContentViewFrameProbe {
    let makeView: (ContentViewFrameProbePoint, String, AnyObject) -> AnyView
}

private struct MenuFrameProbe: View {
    let state: MenuBarState
    let probe: ContentViewFrameProbe

    var body: some View {
        probe.makeView(.shell, state.items.map(\.label).joined(separator: ","), state)
    }
}

private struct ShellFramePresentationHost<Content: View>: View {
    let metrics: GUIFramePresentationMetrics
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frameNativeDrawProbe(domain: .shell, metrics: metrics)
    }
}

private struct UnifiedToolbarHost<Content: View>: View {
    let input: ShellHostInput
    @ViewBuilder let content: (ShellHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct SidebarHost<Content: View>: View {
    let input: ShellHostInput
    @ViewBuilder let content: (ShellHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct EditorColumnHost<Content: View>: View {
    let input: ShellHostInput
    @ViewBuilder let content: (ShellHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct EditorSurfaceHost<Content: View>: View {
    let input: EditorHostInput
    @ViewBuilder let content: (EditorHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct StatusBarHost<Content: View>: View {
    let input: ShellHostInput
    @ViewBuilder let content: (ShellHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct OnboardingModalAccessibilityScope<Content: View>: View {
    let onboardingState: OnboardingState
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .accessibilityHidden(onboardingState.visible)
            .allowsHitTesting(!onboardingState.visible)
    }
}

private struct WindowOverlayHost<Content: View>: View {
    let input: WindowOverlayHostInput
    let metrics: GUIFramePresentationMetrics
    @ViewBuilder let content: (WindowOverlayHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
            .frameNativeDrawProbe(domain: .windowOverlay, metrics: metrics)
    }
}

/// Keeps the whole-window menu aligned to the continuously mounted editor,
/// including when the sidebar or bottom panel changes the editor's origin.
private struct ActMenuEditorBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private enum EditorOverlayAction: Equatable, Sendable {
    case popoverAction(PopoverCardView.Action)
    case selectCompletion(generation: UInt32, itemID: String)
}

private struct EditorOverlayHost<ExtensionContent: View>: View {

    let input: EditorOverlayHostInput
    let metrics: GUIFramePresentationMetrics
    let geometry: EditorGeometry
    let viewportHeight: CGFloat
    let sendAction: ViewActionHandler<EditorOverlayAction>?
    let frameProbe: ContentViewFrameProbe?
    @ViewBuilder let extensionContent: () -> ExtensionContent

    var body: some View {
        ZStack(alignment: .topLeading) {
            let sigCard = input.signatureHelpCardState.card
            if sigCard.isVisible {
                GeometryReader { viewport in
                    anchoredOverlay(row: Int(sigCard.anchorRow), col: Int(sigCard.anchorCol), preferredSide: sigCard.placement == .anchoredBelow ? .below : .above, maxHeight: 220, viewportSize: viewport.size, anchorCellHeight: geometry.actMenuGridCellSize?.height) { placement in
                        if placement.maxHeight > 0 {
                            PopoverCardView(
                                card: sigCard,
                                scrollState: input.signatureHelpCardState,
                                maxWidth: max(0, min(600, viewport.size.width - Spacing.md)),
                                sendAction: translatedAction(EditorOverlayAction.popoverAction)
                            )
                        }
                    }
                }
                .zIndex(10)
            }

            let hoverCard = input.hoverCardState.card
            if hoverCard.isVisible {
                GeometryReader { viewport in
                    let caret = hoverCard.flags.contains(.protectCaret) ? geometry.presentedCaret : nil
                    anchoredOverlay(row: Int(hoverCard.anchorRow), col: Int(hoverCard.anchorCol), preferredSide: hoverCard.placement == .anchoredBelow ? .below : .above, maxHeight: 300, viewportSize: viewport.size, protectedCaret: caret, anchorCellHeight: geometry.actMenuGridCellSize?.height) { placement in
                        if placement.maxHeight > 0 {
                            PopoverCardView(
                                card: hoverCard,
                                scrollState: input.hoverCardState,
                                maxWidth: max(0, min(480, viewport.size.width - Spacing.md)),
                                sendAction: translatedAction(EditorOverlayAction.popoverAction)
                            )
                        }
                    }
                }
                .zIndex(20)
            }

            if let content = input.completionState.content {
                anchoredOverlay(row: content.anchorRow, col: content.anchorCol, preferredSide: .below, maxHeight: 420, gap: 2, anchorCellHeight: geometry.actMenuGridCellSize?.height) { _ in
                    CompletionOverlay(state: input.completionState, sendAction: translatedAction { action in
                        switch action {
                        case .select(let generation, let itemID): .selectCompletion(generation: generation, itemID: itemID)
                        }
                    })
                        .background {
                            probe(
                                .editorOverlay,
                                value: content.items.map(\.label).joined(separator: ","),
                                stateObject: input.completionState
                            )
                        }
                }
                .zIndex(30)
            }

            extensionContent()
        }
        .environment(\.themeColors, input.currentTheme)
        .frameNativeDrawProbe(domain: .editorOverlay, metrics: metrics)
    }

    @ViewBuilder
    private func probe(_ point: ContentViewFrameProbePoint, value: String, stateObject: AnyObject) -> some View {
        if let frameProbe {
            frameProbe.makeView(point, value, stateObject)
        }
    }

    private func translatedAction<ChildAction: Sendable>(_ translate: @escaping @Sendable (ChildAction) -> EditorOverlayAction) -> ViewActionHandler<ChildAction>? {
        guard let sendAction else { return nil }
        return { action in sendAction(translate(action)) }
    }

    private func anchoredOverlay<Content: View>(
        row: Int,
        col: Int,
        preferredSide: AnchoredOverlaySide,
        maxHeight: CGFloat,
        gap: CGFloat = 4,
        viewportSize: CGSize? = nil,
        protectedCaret: CGRect? = nil,
        anchorCellHeight: CGFloat? = nil,
        @ViewBuilder content: @escaping (AnchoredOverlayPlacement) -> Content
    ) -> some View {
        AnchoredEditorOverlay(
            anchorRow: row,
            anchorCol: col,
            cellWidth: geometry.cellWidth,
            cellHeight: anchorCellHeight ?? geometry.cellHeight,
            viewportHeight: viewportSize?.height ?? viewportHeight,
            viewportWidth: viewportSize?.width ?? geometry.viewportWidth,
            gutterPad: anchoredOverlayGutterPad(col: col),
            desiredMaxHeight: maxHeight,
            preferredSide: preferredSide,
            gap: gap,
            protectedCaret: protectedCaret,
            content: content
        )
    }

    private func anchoredOverlayGutterPad(col: Int) -> CGFloat {
        if geometry.gutterCol > 0 {
            return col >= geometry.gutterCol ? geometry.gutterLeftMargin + geometry.gutterRightGap : geometry.gutterLeftMargin
        }

        return 0
    }
}

private struct AnchoredEditorOverlay<Content: View>: View {
    let anchorRow: Int
    let anchorCol: Int
    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let viewportHeight: CGFloat
    let viewportWidth: CGFloat
    let gutterPad: CGFloat
    let desiredMaxHeight: CGFloat
    let preferredSide: AnchoredOverlaySide
    let gap: CGFloat
    let bottomInset: CGFloat
    let protectedCaret: CGRect?
    let content: (AnchoredOverlayPlacement) -> Content

    @State private var measuredHeight: CGFloat = 0
    @State private var measuredWidth: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        anchorRow: Int,
        anchorCol: Int,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        viewportHeight: CGFloat,
        viewportWidth: CGFloat,
        gutterPad: CGFloat,
        desiredMaxHeight: CGFloat,
        preferredSide: AnchoredOverlaySide,
        gap: CGFloat,
        bottomInset: CGFloat = 8,
        protectedCaret: CGRect? = nil,
        @ViewBuilder content: @escaping (AnchoredOverlayPlacement) -> Content
    ) {
        self.anchorRow = anchorRow
        self.anchorCol = anchorCol
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.viewportHeight = viewportHeight
        self.viewportWidth = viewportWidth
        self.gutterPad = gutterPad
        self.desiredMaxHeight = desiredMaxHeight
        self.preferredSide = preferredSide
        self.gap = gap
        self.bottomInset = bottomInset
        self.protectedCaret = protectedCaret
        self.content = content
    }

    private var placement: AnchoredOverlayPlacement {
        AnchoredOverlayPlacement.resolve(anchorRow: anchorRow, cellHeight: cellHeight, measuredHeight: measuredHeight, viewportHeight: viewportHeight, desiredMaxHeight: desiredMaxHeight, preferredSide: preferredSide, gap: gap, bottomInset: bottomInset, protectedCaret: protectedCaret)
    }

    private var offsetX: CGFloat {
        AnchoredOverlayPlacement.offsetX(anchorCol: anchorCol, cellWidth: cellWidth, measuredWidth: measuredWidth, viewportWidth: viewportWidth, gutterPad: gutterPad)
    }

    var body: some View {
        let placement = placement
        content(placement)
            .environment(\.anchoredOverlayContext, AnchoredOverlayContext(side: placement.side, maxHeight: placement.maxHeight))
            .background(
                // Measured before the frame below, which would stretch a short popup to the maximum height and misplace it.
                GeometryReader { geo in
                    Color.clear
                        .preference(key: AnchoredOverlayHeightKey.self, value: geo.size.height)
                        .preference(key: AnchoredOverlayWidthKey.self, value: geo.size.width)
                }
            )
            .frame(maxHeight: placement.maxHeight, alignment: .topLeading)
            .onPreferenceChange(AnchoredOverlayHeightKey.self) { measuredHeight = $0 }
            .onPreferenceChange(AnchoredOverlayWidthKey.self) { measuredWidth = $0 }
            .offset(x: offsetX, y: placement.offsetY)
            .transition(transition(for: placement.side))
    }

    private func transition(for side: AnchoredOverlaySide) -> AnyTransition {
        if reduceMotion {
            return .identity
        }

        let anchor: UnitPoint = side == .above ? .bottomLeading : .topLeading
        let motionY: CGFloat = side == .above ? 6 : -6

        return .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.985, anchor: anchor))
                .combined(with: .offset(x: 0, y: motionY))
                .animation(.easeOut(duration: 0.14)),
            removal: .opacity.animation(.easeIn(duration: 0.08))
        )
    }
}

private struct AnchoredOverlayHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct AnchoredOverlayWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Transparent AppKit hit region that preserves standard title-bar interactions for the custom toolbar.
private struct TitleBarDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        TitleBarDragNSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class TitleBarDragNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            performSystemDoubleClickAction()
            return
        }

        super.mouseDown(with: event)
    }

    private func performSystemDoubleClickAction() {
        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")?.lowercased()
        switch action {
        case "minimize":
            window?.performMiniaturize(nil)
        case "none":
            return
        default:
            window?.performZoom(nil)
        }
    }
}

/// What the title bar shows after the traffic lights: the wordmark at the leading edge and the title centred on the window.
struct TitleBarContent: View {
    let focusedFile: GUIFileIdentity?
    /// The window's semantic title, shown when no file has focus.
    let semanticTitle: String?
    let theme: ThemeColors
    /// Where the wordmark starts: after the traffic lights, or at the leading edge in full screen.
    let leadingInset: CGFloat

    var body: some View {
        TitleBarWordmark()
            .padding(.leading, leadingInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                // Keep the title centred and clear of the wordmark without letting its padding widen the window's content.
                title.padding(.horizontal, leadingInset + TitleBarMetrics.wordmarkWidth + Spacing.lg)
            }
            // Clicks and double-clicks reach the drag region underneath, as on the native title bar.
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private var title: some View {
        if let focusedFile {
            FocusedFileTitleView(identity: focusedFile, theme: theme)
        } else if let semanticTitle {
            Text(verbatim: semanticTitle)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("workspace-semantic-title")
                .anatomyPart("titleBar.semanticTitle", text: semanticTitle)
        }
    }
}

/// The focused file's basename, then its project-relative directory in the secondary colour.
private struct FocusedFileTitleView: View {
    let identity: GUIFileIdentity
    let theme: ThemeColors

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Text(verbatim: identity.basename)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
                .anatomyPart("titleBar.basename", text: identity.basename, font: .body)

            let directory = identity.displayDirectory
            if !directory.isEmpty {
                Text(verbatim: directory)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .anatomyPart("titleBar.directory", text: directory, font: .body)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(identity.accessibilityName)
        .accessibilityIdentifier("workspace-focused-file")
    }
}

/// ContentView observes AppState and switches from a placeholder to the
/// editor surface once the AppDelegate finishes initialization.
///
/// Layout hierarchy:
///   ZStack {
///     VStack { unifiedToolbar, HStack { sidebarBody, editorBody }, statusBar }
///     windowOverlays
///   }
///
/// The title bar is a single row spanning the full window width: the traffic lights, the wordmark and the centred focused-file title.
/// The active sidebar's header sits at the top of the sidebar column, below it.
public struct ContentView<EditorSurface: View>: View {
    let gui: GUIState
    let encoderProvider: () -> OutboundActionEncoding?
    var encoder: OutboundActionEncoding? { encoderProvider() }
    var sendAction: ViewActionHandler<OutboundAction>? {
        guard let encoder else { return nil }
        return { action in
            encoder.send(action)
        }
    }
    private func translatedAction<Action: Sendable>(_ translate: @escaping @Sendable (Action) -> OutboundAction) -> ViewActionHandler<Action>? {
        guard let sendAction else { return nil }
        return { action in
            sendAction(translate(action))
        }
    }
    /// Editor geometry read just-in-time inside the body. This is a closure (not
    /// a stored value) so each read reflects the live editor metrics: a value
    /// computed in MingaApp's body would go stale because MingaApp under-renders
    /// relative to ContentView.
    let editorGeometry: () -> EditorGeometry
    /// Window chrome. A plain value is safe: its inputs are `@Observable` on
    /// AppState, so it stays fresh across ContentView body re-evaluations.
    let chrome: WindowChrome
    /// Called when the agent chat visibility changes so the app can hide/show the
    /// Metal editor NSView layer underneath the SwiftUI chat overlay.
    let onAgentChatVisibleChange: (Bool) -> Void
    private let sendPickerKey: (@MainActor (UInt32, UInt8) -> Void)?
    @ViewBuilder let makeEditorSurface: () -> EditorSurface

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.sidebarLayoutObservation) private var sidebarLayoutObservation

    @State private var rightPaneHeight: CGFloat = 600
    /// How tall the open bottom drawers and panels stand above the status bar, as laid out, so a notification card sits above them and never covers their footer controls.
    @State private var bottomDrawerHeight: CGFloat = 0
    @State private var sidebarWidth: CGFloat = SidebarSizing.defaultWidth
    @State private var rightSidebarWidth: CGFloat = SidebarSizing.columnWidth * 36
    @Namespace private var frontendExtensionNamespace

    let frameProbe: ContentViewFrameProbe?

    public init(
        gui: GUIState,
        encoder: @escaping () -> OutboundActionEncoding?,
        editorGeometry: @escaping () -> EditorGeometry,
        chrome: WindowChrome,
        onAgentChatVisibleChange: @escaping (Bool) -> Void,
        sendPickerKey: (@MainActor (UInt32, UInt8) -> Void)? = nil,
        @ViewBuilder makeEditorSurface: @escaping () -> EditorSurface
    ) {
        self.gui = gui
        self.encoderProvider = encoder
        self.editorGeometry = editorGeometry
        self.chrome = chrome
        self.onAgentChatVisibleChange = onAgentChatVisibleChange
        self.sendPickerKey = sendPickerKey
        self.makeEditorSurface = makeEditorSurface
        frameProbe = nil
    }

    init(
        gui: GUIState,
        encoder: @escaping () -> OutboundActionEncoding?,
        editorGeometry: @escaping () -> EditorGeometry,
        chrome: WindowChrome,
        onAgentChatVisibleChange: @escaping (Bool) -> Void,
        frameProbe: ContentViewFrameProbe,
        @ViewBuilder makeEditorSurface: @escaping () -> EditorSurface
    ) {
        self.gui = gui
        self.encoderProvider = encoder
        self.editorGeometry = editorGeometry
        self.chrome = chrome
        self.onAgentChatVisibleChange = onAgentChatVisibleChange
        self.sendPickerKey = nil
        self.makeEditorSurface = makeEditorSurface
        self.frameProbe = frameProbe
    }

    @ViewBuilder
    private func frameProbeView(_ point: ContentViewFrameProbePoint, value: String, stateObject: AnyObject) -> some View {
        if let frameProbe {
            frameProbe.makeView(point, value, stateObject)
        }
    }

    /// Notification cards stand 18pt above whatever is open at the bottom of the editor column: any drawer (Show output, Tasks, Diagnostics, Quickfix, the picker, the output drawer) and extension bottom panels. The height is measured from layout rather than recomputed per drawer, so a resized drawer or a new one is covered too.
    private func notificationCenterBottomInset(_ input: WindowOverlayHostInput) -> CGFloat {
        StatusBarView.height + bottomDrawerHeight + 18
    }

    static func titlePresentation(
        focusedFile: GUIFileIdentity?,
        onboardingVisible: Bool,
        chromeTitle: String
    ) -> (focusedFile: GUIFileIdentity?, navigationTitle: String) {
        if onboardingVisible {
            return (nil, chromeTitle)
        }
        return (focusedFile, focusedFile?.accessibilityName ?? chromeTitle)
    }

    public var body: some View {
        let metrics: GUIFramePresentationMetrics = gui.presentationMetrics
        let shellInput: ShellHostInput = gui.shellInput
        let editorInput: EditorHostInput = gui.editorInput
        let editorOverlayInput: EditorOverlayHostInput = gui.editorOverlayInput
        let windowOverlayInput: WindowOverlayHostInput = gui.windowOverlayInput
        let titleInfo = Self.titlePresentation(
            focusedFile: gui.focusedFileIdentity,
            onboardingVisible: windowOverlayInput.onboardingState.visible,
            chromeTitle: chrome.title
        )
        let colorScheme: ColorScheme = chrome.backgroundIsDark ? .dark : .light

        return ZStack {
            OnboardingModalAccessibilityScope(onboardingState: windowOverlayInput.onboardingState) {
                shellFrameContent(
                    metrics: metrics,
                    shellInput: shellInput,
                    editorInput: editorInput,
                    editorOverlayInput: editorOverlayInput,
                    focusedFile: titleInfo.focusedFile,
                    onboardingVisible: windowOverlayInput.onboardingState.visible
                )
            }
            WindowOverlayHost(input: windowOverlayInput, metrics: metrics) { input in
                ZStack {
                    OnboardingModalAccessibilityScope(onboardingState: input.onboardingState) {
                        frontendExtensionRuntimeLayer(input)
                    }
                    windowOverlays(input)
                }
            }
        }
        .overlayPreferenceValue(ActMenuEditorBoundsKey.self) { editorBounds in
            OnboardingModalAccessibilityScope(onboardingState: windowOverlayInput.onboardingState) {
                actMenuOverlay(editorBounds: editorBounds, windowOverlayInput: windowOverlayInput, metrics: metrics)
            }
        }
        .navigationTitle(titleInfo.navigationTitle)
        .ignoresSafeArea(.container, edges: .top)
        .preferredColorScheme(colorScheme)
    }

    @ViewBuilder
    private func shellFrameContent(
        metrics: GUIFramePresentationMetrics,
        shellInput: ShellHostInput,
        editorInput: EditorHostInput,
        editorOverlayInput: EditorOverlayHostInput,
        focusedFile: GUIFileIdentity?,
        onboardingVisible: Bool
    ) -> some View {
        ShellFramePresentationHost(metrics: metrics) {
            VStack(spacing: 0) {
                UnifiedToolbarHost(input: shellInput) { input in
                    unifiedToolbar(input, focusedFile: focusedFile)
                }
                GeometryReader { shell in
                    let width = shell.size.width
                    let layout = sidebarLayoutObservation
                    let dockPanels = shellInput.extensionPanelsState.cards(for: .dockRight)
                    let budget = Self.sidebarWidthBudget(
                        width: width, dockPanels: dockPanels,
                        cellWidth: dockPanels.isEmpty ? 0 : (layout?.cellWidth ?? editorGeometry().cellWidth),
                        verticalDividerCount: layout?.context?.verticalDividerCount ?? 0
                    )
                    let split = sidebarAllocation(shellInput, budget: budget)
                    let editorColumnWidth = max(0, width - split.left - split.right)
                    let capacity: SidebarCapacitySample? = width > 0 && width.isFinite
                        ? layout?.context.map { SidebarCapacitySample(context: $0, slots: budget.slots) }
                        : nil
                    HStack(spacing: 0) {
                        SidebarHost(input: shellInput) { input in
                            if split.left > 0 {
                                sidebarBody(input)
                                    .onAppear { applyActiveSidebarPreferredWidth(input) }
                                    .onChange(of: input.activeSidebarSlot) { _, _ in
                                        applyActiveSidebarPreferredWidth(input)
                                    }
                            }
                        }
                        .frame(width: split.left)
                        .zIndex(1)
                        EditorColumnHost(input: shellInput) { input in
                            editorBody(
                                input,
                                editorInput: editorInput,
                                editorOverlayInput: editorOverlayInput,
                                metrics: metrics,
                                dockPanels: dockPanels,
                                dockWidth: budget.dockWidth,
                                paneWidth: max(0, editorColumnWidth - budget.dockWidth)
                            )
                        }
                        .frame(width: editorColumnWidth)
                        .clipped()
                        SidebarHost(input: shellInput) { input in
                            if split.right > 0, let slot = input.trailingSidebarSlot {
                                SidebarContainer(
                                    input: input, activeSlot: slot,
                                    sendAction: translatedAction(FrontendActionComposition.outbound),
                                    sidebarWidth: $rightSidebarWidth, frameProbe: frameProbe
                                )
                            }
                        }
                        .frame(width: split.right)
                        .zIndex(1)
                    }
                    .onChange(of: capacity, initial: true) { _, sample in
                        if let sample { layout?.report(sample) }
                    }
                }
                StatusBarHost(input: shellInput) { input in
                    statusBar(input, onboardingVisible: onboardingVisible)
                }
            }
        }
    }

    @ViewBuilder
    private func actMenuOverlay(
        editorBounds: Anchor<CGRect>?,
        windowOverlayInput: WindowOverlayHostInput,
        metrics: GUIFramePresentationMetrics
    ) -> some View {
        if !windowOverlayInput.protocolErrorState.isPresented {
            ActMenuOverlay(
                state: gui.actMenuState, editorBounds: editorBounds, editorGeometry: editorGeometry,
                sendAction: translatedAction { (action: ActMenuOverlay.Action) in
                    .actMenuAction(offerID: action.offerID, actionID: action.actionID,
                                   targetVisible: action.targetVisible)
                }
            )
            .environment(\.themeColors, windowOverlayInput.currentTheme)
            .frameNativeDrawProbe(domain: .windowOverlay, metrics: metrics)
        }
    }

    static func sidebarWidthBudget(
        width: CGFloat, dockPanels: [Wire.PopoverCard], cellWidth: CGFloat, verticalDividerCount: Int
    ) -> SidebarWidthBudget {
        // Resolve percentage/auto widths before allocating either rail, so showing
        // or dragging a rail never changes the unrelated dock's reservation.
        let dockWidth = dockPanels.reduce(CGFloat.zero) { current, panel in
            max(current, panelCrossSize(
                extentKind: panel.extentKind, extentValue: panel.extentValue,
                cellExtent: cellWidth, basis: width, minimum: 160
            ))
        }
        return SidebarWidthBudget(width: width, dockWidth: dockWidth, verticalDividerCount: verticalDividerCount)
    }

    private func sidebarAllocation(_ input: ShellHostInput, budget: SidebarWidthBudget) -> (left: CGFloat, right: CGFloat) {
        let right = input.trailingSidebarSlot
        let focused: Bool
        if case .structuredList(let rail) = right { focused = rail.list.focused } else { focused = false }
        return budget.allocation(
            left: input.activeSidebarSlot == nil ? 0 : sidebarWidth,
            right: right == nil ? 0 : rightSidebarWidth,
            rightFocused: focused
        )
    }

    private func applyActiveSidebarPreferredWidth(_ input: ShellHostInput) {
        sidebarWidth = SidebarSizing.widthByApplyingPreferred(
            for: input.activeSidebarSlot,
            fileTreeColumns: input.fileTreeState.treeWidth,
            currentWidth: sidebarWidth
        )
    }

    // MARK: - Title Bar

    /// Traffic lights, the wordmark, and the centred focused-file title (docs/design/surfaces.md, "Title bar"). Nothing else.
    @ViewBuilder
    private func unifiedToolbar(_ input: ShellHostInput, focusedFile: GUIFileIdentity?) -> some View {
        let theme = input.currentTheme
        TitleBarContent(
            focusedFile: focusedFile,
            semanticTitle: chrome.title == "Minga" ? nil : chrome.title,
            theme: theme,
            leadingInset: chrome.titleBarLeadingInset
        )
        .frame(maxWidth: .infinity)
        .frame(height: chrome.titleBarHeight)
        .offset(y: chrome.titleBarCenterY - chrome.titleBarHeight / 2)
        .background {
            ZStack {
                theme.roleColor(.surfaceBar)
                TitleBarDragRegion()
                    .accessibilityHidden(true)
            }
        }
        .background {
            if let frameProbe {
                MenuFrameProbe(state: gui.menuBarState, probe: frameProbe)
            }
        }
    }

    // MARK: - Sidebar Body

    private func sidebarBody(_ input: ShellHostInput) -> some View {
        // Keep a leading layout subview even when its width is zero, so the editor keeps its identity.
        HStack(spacing: 0) {
            if let activeSlot = input.activeSidebarSlot {
                SidebarContainer(
                    input: input,
                    activeSlot: activeSlot,
                    sendAction: translatedAction(FrontendActionComposition.outbound),
                    sidebarWidth: $sidebarWidth,
                    frameProbe: frameProbe
                )
            }
        }
    }


    // MARK: - Editor Body


    private func editorBody(
        _ input: ShellHostInput,
        editorInput: EditorHostInput,
        editorOverlayInput: EditorOverlayHostInput,
        metrics: GUIFramePresentationMetrics,
        dockPanels: [Wire.PopoverCard],
        dockWidth: CGFloat,
        paneWidth: CGFloat
    ) -> some View {
        VStack(spacing: 0) {
            if input.searchState.visible {
                SearchToolbar(
                    searchState: input.searchState,
                    sendAction: translatedAction(FrontendActionComposition.outbound)
                )
                .transition(
                    reduceMotion
                        ? .opacity.animation(.easeInOut(duration: 0.1))
                        : .move(edge: .top)
                            .combined(with: .opacity)
                            .animation(.easeInOut(duration: 0.15))
                )
            }

            HStack(spacing: 0) {
                EditorSurfaceHost(input: editorInput) { focusedInput in
                    editorSurface(
                        focusedInput,
                        overlayInput: editorOverlayInput,
                        metrics: metrics,
                        tasksFocused: !input.pickerState.switcherVisible && input.tasksDrawerState.visible && input.tasksDrawerState.drawer.focused
                    )
                }
                .frame(width: dockPanels.isEmpty ? nil : paneWidth)

                extensionRightPanels(dockPanels, width: dockWidth, theme: input.currentTheme)
            }
            .onChange(of: input.agentChatState.visible) { _, visible in
                onAgentChatVisibleChange(visible)
            }

            // The drawers and bottom panels as one measured stack, so notification cards can stand above it.
            VStack(spacing: 0) {
                if input.pickerState.switcherVisible {
                    PickerOverlay(
                        state: input.pickerState,
                        sendAction: translatedAction(FrontendActionComposition.outbound),
                        sendKey: sendPickerKey,
                        drawerAvailableHeight: rightPaneHeight
                    )
                } else {
                    if input.tasksDrawerState.visible {
                        TasksDrawerView(
                            state: input.tasksDrawerState,
                            sendAction: translatedAction(FrontendActionComposition.outbound),
                            availableHeight: rightPaneHeight
                        )
                    }

                    if input.diagnosticsDrawerState.list.offer != 0 {
                        StructuredListView(
                            state: input.diagnosticsDrawerState,
                            sendAction: translatedAction(FrontendActionComposition.outbound),
                            availableHeight: rightPaneHeight
                        )
                    }

                    if input.quickfixDrawerState.list.offer != 0 {
                        StructuredListView(
                            state: input.quickfixDrawerState,
                            sendAction: translatedAction(FrontendActionComposition.outbound),
                            availableHeight: rightPaneHeight
                        )
                    }

                    if input.installOutputDrawerState.list.offer != 0 {
                        StructuredListView(
                            state: input.installOutputDrawerState,
                            sendAction: translatedAction(FrontendActionComposition.outbound),
                            availableHeight: rightPaneHeight
                        )
                    }

                    if input.snapshotDrawerState.list.offer != 0 {
                        StructuredListView(
                            state: input.snapshotDrawerState,
                            sendAction: translatedAction(FrontendActionComposition.outbound),
                            availableHeight: rightPaneHeight
                        )
                    }

                    if input.outputDrawerState.list.offer != 0 {
                        StructuredListView(
                            state: input.outputDrawerState,
                            sendAction: translatedAction(FrontendActionComposition.outbound),
                            availableHeight: rightPaneHeight
                        )
                    }
                }

                extensionBottomPanels(input)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                bottomDrawerHeight = height
            }

            if input.minibufferState.visible {
                MinibufferView(
                    state: input.minibufferState,
                    sendAction: translatedAction(FrontendActionComposition.outbound)
                )
                .transition(
                    reduceMotion
                        ? .opacity.animation(.easeInOut(duration: 0.1))
                        : .move(edge: .bottom)
                            .combined(with: .opacity)
                            .animation(.easeInOut(duration: 0.15))
                )
            }
        }
        // Bottom drawers and panels size against the editor column's full height, not the height left after they open.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            rightPaneHeight = height
        }
    }

    // MARK: - Editor Surface (Metal + editor-local overlays)

    private func editorSurface(
        _ input: EditorHostInput,
        overlayInput: EditorOverlayHostInput,
        metrics: GUIFramePresentationMetrics,
        tasksFocused: Bool
    ) -> some View {
        let geo = editorGeometry()
        return ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                // The Metal surface is unconditional so its AppKit and resident identity survives.
                makeEditorSurface()
                    .anchorPreference(key: ActMenuEditorBoundsKey.self, value: .bounds) { $0 }
                    // A presentation tint only: the resident Metal view, cursor and mouse mapping stay intact.
                    .overlay {
                        if tasksFocused {
                            input.currentTheme.editorBg.opacity(0.3)
                                .anatomyPart("editor.tasksDimming")
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }

                if !input.splitPaneHeaderState.headers.isEmpty,
                   let placement = input.agentChatState.conversationPaneGeometry {
                    splitPaneHeadersLayer(input, geometry: placement)
                }

                if !input.taskReviewPaneState.panes.isEmpty,
                   let placement = input.agentChatState.conversationPaneGeometry {
                    taskReviewPanes(input, placement: placement)
                }

                if input.agentChatState.visible, let rect = input.agentChatState.conversationRect,
                   let geometry = input.agentChatState.conversationPaneGeometry {
                    agentConversationSurface(input, rect: rect, geometry: geometry)
                }

                if input.emptyStateState.visible {
                    EmptyStateView(
                        state: input.emptyStateState,
                        sendAction: translatedAction(FrontendActionComposition.outbound)
                    )
                    .background {
                        frameProbeView(
                            .editor,
                            value: input.emptyStateState.sections.flatMap(\.items).map(\.label).joined(separator: ","),
                            stateObject: input.emptyStateState
                        )
                    }
                }
            }
            .accessibilityHidden(input.agentHelpState.visible)
            .allowsHitTesting(!input.agentHelpState.visible)

            if input.agentHelpState.visible {
                AgentHelpView(
                    state: input.agentHelpState,
                    sendAction: translatedAction(FrontendActionComposition.outbound)
                )
            }

            EditorOverlayHost(
                input: overlayInput,
                metrics: metrics,
                geometry: geo,
                viewportHeight: rightPaneHeight,
                sendAction: translatedAction { (action: EditorOverlayAction) in
                    switch action {
                    case .popoverAction(let action):
                        FrontendActionComposition.outbound(action)
                    case .selectCompletion(let generation, let itemID):
                        .semanticItemActivate(surface: .completion, intent: 1, generation: generation, itemID: Data(itemID.utf8))
                    }
                },
                frameProbe: frameProbe
            ) {
                extensionOverlayLayer(overlayInput)
            }
        }
    }

    /// Review panes fill their committed splits with the same projection as the conversation pane:
    /// the accepted row pitch, and the native remainder for a pane on the last grid row or column.
    private func taskReviewPanes(_ input: EditorHostInput, placement: ConversationPaneGeometry) -> some View {
        GeometryReader { viewport in
            ForEach(input.taskReviewPaneState.panes) { pane in
                if let frame = pane.frame(in: placement, viewport: viewport.size, displayScale: displayScale) {
                    let owner = gui.focusOwnerState.decodedOwner
                    TaskReviewPaneView(
                        pane: pane, state: input.taskReviewPaneState,
                        focused: owner?.surface == 0 && owner?.windowID == UInt32(pane.id),
                        theme: input.currentTheme,
                        sendAction: translatedAction { (action: TaskReviewPaneView.Action) in
                            switch action {
                            case .intent(let windowID, let generation, let offer, let intent):
                                .taskReviewAction(windowID: windowID, generation: generation, offer: offer, intent: intent)
                            case .scroll(let windowID, let rows):
                                .scrollBatch(windowID: windowID, deltaLines: rows, direction: rows > 0 ? 0 : 1)
                            case .executeCommand(let name):
                                .executeCommand(name: name)
                            }
                        }
                    )
                    .frame(width: frame.width, height: frame.height)
                    .clipped()
                    .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
    }

    private func splitPaneHeadersLayer(_ input: EditorHostInput, geometry: ConversationPaneGeometry) -> some View {
        GeometryReader { viewport in
            ForEach(input.splitPaneHeaderState.headers) { entry in
                let paneFrame = geometry.frame(
                    for: entry.totalRect,
                    viewport: viewport.size,
                    displayScale: displayScale
                )
                let split = geometry.splitHeaderFrames(for: paneFrame, hasHeader: true)
                if let headerFrame = split.headerFrame {
                    SplitPaneHeaderView(
                        kind: .file(entry.fileIdentity, icon: entry.fileIcon, reviewSource: entry.reviewSource),
                        focused: entry.fileIdentity.isFocused,
                        accessibilityID: "minga.pane-header.\(entry.id).\(entry.generation)",
                        onFocus: {
                            encoder?.send(.focusWindow(windowID: entry.id, generation: entry.generation))
                        }
                    )
                    .frame(width: headerFrame.width, height: headerFrame.height)
                    .offset(x: headerFrame.minX, y: headerFrame.minY)
                }
            }
        }
    }

    private func agentConversationSurface(_ input: EditorHostInput, rect: GUICellRect, geometry: ConversationPaneGeometry) -> some View {
        let peek = input.subagentPeekState
        let pane = peek.metadata.pane
        return GeometryReader { viewport in
            let paneFrame = geometry.frame(
                for: rect, viewport: viewport.size, displayScale: displayScale
            )
            let split = geometry.splitHeaderFrames(
                for: paneFrame,
                hasHeader: input.agentChatState.paneLabel != .none
            )
            let bodyFrame = split.contentFrame
            ZStack(alignment: .topLeading) {
                if let headerFrame = split.headerFrame {
                    SplitPaneHeaderView(
                        kind: .agent(
                            status: input.agentChatState.status,
                            title: input.agentChatState.title,
                            startedAtUnixMs: input.agentChatState.sessionStartedAtUnixMs
                        ),
                        focused: input.agentChatState.paneLabel == .focused,
                        accessibilityID: "minga.agent-pane-header",
                        onFocus: {
                            if let target = input.agentChatState.paneTarget {
                                encoder?.send(.focusWindow(windowID: target.windowID, generation: target.generation))
                            }
                        }
                    )
                    .frame(width: headerFrame.width, height: headerFrame.height)
                    .offset(x: headerFrame.minX, y: headerFrame.minY)
                }
                AgentChatView(
                    state: input.agentChatState,
                    queueState: input.agentQueueState,
                    peekState: peek,
                    dropState: input.conversationDropState,
                    assetThumbnailCache: input.assetThumbnailCache,
                    editTimelineListState: input.editTimelineListState,
                    isInsertMode: input.agentChatState.isPromptInsertMode,
                    sendAction: translatedAction(FrontendActionComposition.outbound)
                )
                .frame(width: bodyFrame.width, height: bodyFrame.height)
                .clipped()
                .offset(x: bodyFrame.minX, y: bodyFrame.minY)

                if let pane {
                    let child = pane.peekRect
                    let rawPeekFrame = geometry.frame(
                        for: GUICellRect(row: child.row, col: child.col, width: child.width, height: child.height),
                        viewport: viewport.size, displayScale: displayScale
                    )
                    let peekTop = max(rawPeekFrame.minY, bodyFrame.minY)
                    let peekHeight = max(0, rawPeekFrame.maxY - peekTop)
                    SubagentPeekView(pane: pane, details: peek.matchingDetails, transcript: peek.transcript, sendAction: translatedAction(FrontendActionComposition.outbound), resultScrollAttachment: peek.resultScrollAttachment)
                        .frame(width: rawPeekFrame.width, height: peekHeight)
                        .clipped()
                        .offset(x: rawPeekFrame.minX, y: peekTop)
                }
            }
        }
    }


    /// Origin (in points) of a window's text rect on the editor surface, matching the
    /// Metal renderer's per-window text origin: `textCol * cellW + gutterPad - scrollLeft *
    /// cellW` horizontally and `textRow * cellH` vertically. Overlay row/col are
    /// window-local text coordinates, so an entry then lands at `origin + col*cellW`.
    nonisolated static func overlayContentOrigin(
        textCol: UInt16,
        textRow: UInt16,
        scrollLeft: UInt16,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        gutterPad: CGFloat
    ) -> CGPoint {
        overlayContentOrigin(
            textCol: textCol,
            y: CGFloat(textRow) * cellHeight,
            scrollLeft: scrollLeft,
            cellWidth: cellWidth,
            gutterPad: gutterPad
        )
    }

    nonisolated static func overlayContentOrigin(
        textCol: UInt16,
        y: CGFloat,
        scrollLeft: UInt16,
        cellWidth: CGFloat,
        gutterPad: CGFloat
    ) -> CGPoint {
        CGPoint(
            x: CGFloat(textCol) * cellWidth + gutterPad - CGFloat(scrollLeft) * cellWidth,
            y: y
        )
    }

    /// Editor-surface overlays contributed by extensions (gui_extension_overlay, 0x9C).
    /// Overlay row/col are window-local text coordinates, so each window's origin is derived
    /// from that window's retained pane geometry (`textRect`) and horizontal scroll
    /// (`scrollLeft`), which is how the Metal renderer positions the window's text. This
    /// keeps overlays aligned in split panes and under horizontal scroll. Falls back to the
    /// active window's gutter column when pane geometry has not been retained yet.
    @ViewBuilder
    private func extensionOverlayLayer(_ input: EditorOverlayHostInput) -> some View {
        if !input.extensionOverlayState.entries.isEmpty {
            let geo = editorGeometry()
            let cw = geo.cellWidth
            let ch = geo.cellHeight
            let frameGutterCols = UInt16(geo.gutterCol)
            let gutterPad: CGFloat = frameGutterCols > 0
                ? geo.gutterLeftMargin + geo.gutterRightGap
                : 0

            ForEach(input.extensionOverlayState.windowIDs, id: \.self) { wid in
                let content = input.windowContent(for: wid)
                let geometry = content?.paneGeometry
                let scrollLeft = content?.scrollLeft ?? 0
                let hasPaneHeader = content?.fileIdentity?.showsLabel == true
                let textRowY = hasPaneHeader
                    ? CGFloat(geometry?.textRect.row ?? 0) * ch + PaneHeaderMetrics.height
                    : CGFloat(geometry?.textRect.row ?? 0) * ch
                let origin = Self.overlayContentOrigin(
                    textCol: geometry?.textRect.col ?? frameGutterCols,
                    y: textRowY,
                    scrollLeft: scrollLeft,
                    cellWidth: cw,
                    gutterPad: gutterPad
                )

                ExtensionOverlayView(
                    overlayState: input.extensionOverlayState,
                    windowID: wid,
                    cellWidth: cw,
                    cellHeight: ch,
                    contentOrigin: origin,
                    firstColumn: scrollLeft,
                    columnCount: geometry?.textRect.width ?? 0,
                    rowCount: geometry?.textRect.height ?? 0
                )
                .background {
                    frameProbeView(
                        .extensionOverlay,
                        value: input.extensionOverlayState.entries.map(\.content).joined(separator: ","),
                        stateObject: input.extensionOverlayState
                    )
                }
            }
        }
    }

    // MARK: - Extension Panels (`gui_popover_card`, surface 131)

    /// One extension panel rendered as a shared popover card.
    @ViewBuilder
    private func extensionPanelCard(
        _ panel: Wire.PopoverCard,
        theme: ThemeColors
    ) -> some View {
        PopoverCardView(
            card: panel,
            sendAction: translatedAction(FrontendActionComposition.outbound)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.treeBg)
    }

    /// Resolves an extension panel's requested cross-axis size to points.
    /// Clamped to `[minimum, basis * 0.8]` so a panel can neither vanish nor crowd out the editor.
    nonisolated static func panelCrossSize(
        extentKind: Wire.PopoverExtentKind,
        extentValue: UInt16,
        cellExtent: CGFloat,
        basis: CGFloat,
        minimum: CGFloat
    ) -> CGFloat {
        let requested: CGFloat
        switch extentKind {
        case .percent:
            requested = basis * CGFloat(extentValue) / 100
        case .lines:
            requested = CGFloat(extentValue) * cellExtent
        case .auto:
            requested = basis * 0.3
        }
        return min(max(requested, minimum), basis * 0.8)
    }

    private func panelCrossSize(
        _ panel: Wire.PopoverCard,
        cellExtent: CGFloat,
        basis: CGFloat,
        minimum: CGFloat
    ) -> CGFloat {
        Self.panelCrossSize(
            extentKind: panel.extentKind,
            extentValue: panel.extentValue,
            cellExtent: cellExtent,
            basis: basis,
            minimum: minimum
        )
    }

    /// Right-docked extension panels (`dockRight`), shown as a sidebar column sized to
    /// the widest panel's requested size.
    @ViewBuilder
    private func extensionRightPanels(_ panels: [Wire.PopoverCard], width: CGFloat, theme: ThemeColors) -> some View {
        if !panels.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(panels) { panel in
                        extensionPanelCard(panel, theme: theme)
                        Divider()
                    }
                }
                .modernOverlayScrollbars(isLightSurface: theme.isLightSurface)
            }
            .frame(width: width)
            .background(theme.treeBg)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(theme.treeSeparatorFg.opacity(0.4))
                    .frame(width: 1)
            }
        }
    }

    /// Bottom-docked extension panels (`dockBottom`), shown above the status bar, sized to
    /// the tallest panel's requested size.
    @ViewBuilder
    private func extensionBottomPanels(_ input: ShellHostInput) -> some View {
        let panels = input.extensionPanelsState.cards(for: .dockBottom)
        let theme = input.currentTheme
        if !panels.isEmpty {
            let ch = editorGeometry().cellHeight
            let height = panels
                .map { panelCrossSize($0, cellExtent: ch, basis: rightPaneHeight, minimum: 80) }
                .max() ?? (rightPaneHeight * 0.4)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(panels) { panel in
                        extensionPanelCard(panel, theme: theme)
                    }
                }
                .modernOverlayScrollbars(isLightSurface: theme.isLightSurface)
            }
            .frame(maxHeight: height)
            .background(theme.treeBg)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(theme.treeSeparatorFg.opacity(0.4))
                    .frame(height: 1)
            }
        }
    }

    /// Floating extension panels (`floating`), centered over the workspace.
    @ViewBuilder
    private func extensionFloatPanels(_ input: WindowOverlayHostInput) -> some View {
        let panels = input.extensionPanelsState.cards(for: .floating)
        let theme = input.currentTheme
        if !panels.isEmpty {
            VStack(spacing: Spacing.lg) {
                ForEach(panels) { panel in
                    extensionPanelCard(panel, theme: theme)
                        .frame(maxWidth: 500)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.lg))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.lg)
                                .stroke(theme.treeSeparatorFg.opacity(0.4))
                        )
                        .shadow(radius: 12)
                }
            }
        }
    }

    // MARK: - Status Bar (full window width)

    private func statusBar(_ input: ShellHostInput, onboardingVisible: Bool) -> some View {
        StatusBarView(
            state: input.statusBarState,
            feedbackState: input.feedbackState,
            onboardingVisible: onboardingVisible,
            sendAction: translatedAction(FrontendActionComposition.outbound)
        )
    }

    // MARK: - Frontend Extension Runtime

    @ViewBuilder
    private func frontendExtensionRuntimeLayer(_ input: WindowOverlayHostInput) -> some View {
        let context = FrontendExtensionViewContext(
            theme: input.currentTheme,
            sendAction: translatedAction(FrontendActionComposition.outbound),
            namespace: frontendExtensionNamespace
        )
        ForEach(input.frontendExtensions.activeExtensionIDs, id: \.self) { extensionID in
            if let view = input.frontendExtensions.view(for: extensionID, context: context) {
                view
            }
        }
    }

    // MARK: - Window Overlays (floating UI on top of everything)

    @ViewBuilder
    private func windowOverlays(_ input: WindowOverlayHostInput) -> some View {
        OnboardingModalAccessibilityScope(onboardingState: input.onboardingState) {
            ZStack {
                PickerOverlay(
                    state: input.pickerState,
                    sendAction: translatedAction(FrontendActionComposition.outbound),
                    sendKey: sendPickerKey
                )
                .padding(.top, chrome.titleBarHeight)
                .background {
                    frameProbeView(
                        .windowOverlay,
                        value: input.pickerState.items.map(\.label).joined(separator: ","),
                        stateObject: input.pickerState
                    )
                }

                // Which-key docks edge-to-edge flush above the modeline with a 16 pt internal content inset matching StatusBarView.sideInset,
                // never over the modeline. It paints above the picker: the mode pill opens a picker's own keys over it.
                WhichKeyOverlay(state: input.whichKeyState, sendAction: translatedAction(FrontendActionComposition.outbound))
                    .padding(.top, Spacing.md)
                    .padding(.bottom, StatusBarView.height)

                let floatCard = input.floatPopupCardState.card
                if floatCard.isVisible {
                    if floatCard.flags.contains(.dismissOnOutsideClick) {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                sendAction?(.surfaceAction(surface: .popoverCard(.floatPopup), offer: floatCard.offer, actionID: "close", rowID: 0))
                            }
                    }
                    let geo = editorGeometry()
                    PopoverCardView(
                        card: floatCard,
                        scrollState: input.floatPopupCardState,
                        maxWidth: max(240, 82 * geo.cellWidth),
                        maxHeight: floatCard.extentKind == .lines && floatCard.extentValue > 0 ? CGFloat(floatCard.extentValue) * geo.cellHeight : nil,
                        sendAction: translatedAction(FrontendActionComposition.outbound)
                    )
                }

                extensionFloatPanels(input)

                NotificationCenterView(
                    state: input.notificationCenterState,
                    sendAction: translatedAction(FrontendActionComposition.outbound),
                    bottomInset: notificationCenterBottomInset(input)
                )
            }
        }

        OnboardingView(
            state: input.onboardingState,
            statusBarState: gui.statusBarState,
            sendAction: translatedAction(FrontendActionComposition.outbound)
        )
        .padding(.top, chrome.titleBarHeight)
        .padding(.bottom, StatusBarView.height)

        NewProjectModalView(
            state: input.newProjectModalState,
            sendAction: translatedAction(FrontendActionComposition.outbound)
        )
        .padding(.top, chrome.titleBarHeight)
        .padding(.bottom, StatusBarView.height)

        LatencyHUDOverlay(state: input.latencyHUDState)

        ResyncOverlay(
            state: input.resyncState,
            onRetry: { lastGoodFrameSeq, generation in
                encoder?.send(.requestKeyframe(lastGoodFrameSequence: lastGoodFrameSeq, generation: generation))
            }
        )

        if input.protocolErrorState.isPresented {
            ProtocolErrorOverlay(state: input.protocolErrorState)
        }
    }
}

// MARK: - Canvas preview

/// Builds a fully-populated `GUIState` for the canvas shell preview. No `AppState`,
/// no `EditorNSView`, and no Metal are involved: `ContentView` renders entirely
/// from injected `MingaUI` values, so the whole shell lays out in Xcode's canvas
/// with a placeholder rect where the Metal editor surface would be.
private func fullShellPreviewGUI() -> GUIState {
    let gui = GUIState()
    PreviewFixtures.applyPreviewTheme(to: gui.themeColors)
    PreviewFixtures.populateFileTree(gui.fileTreeState)
    gui.statusBarState.update(from: PreviewFixtures.statusBarUpdate(agentVisible: false))
    // Mark the file-tree sidebar visible so the shell shows the sidebar.
    gui.fileTreeState.visible = true
    return gui
}

#Preview("Full Shell", traits: .mingaChrome) {
    ContentView(
        gui: fullShellPreviewGUI(),
        encoder: { ClosureOutboundActionEncoder { _ in .accepted } },
        editorGeometry: { .preview },
        chrome: .preview,
        onAgentChatVisibleChange: { _ in }
    ) {
        Color(red: 0.12, green: 0.12, blue: 0.14)
            .overlay(Text("editor surface").foregroundStyle(.secondary))
    }
    .frame(width: 1200, height: 800)
}
