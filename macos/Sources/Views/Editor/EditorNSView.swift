/// MTKView subclass that handles Metal rendering and keyboard/mouse input.
///
/// This is the core editor surface. It receives raw key events and translates
/// them to protocol encoder calls. AppKit delivers draw opportunities; only
/// the view's redraw owner can take one for a committed or local change.
///
/// Wrapped by EditorView (NSViewRepresentable) for use in SwiftUI.

import MingaUI
import AppKit
import SwiftUI
import os
import Synchronization
import MetalKit
import MingaProtocol
import MingaRustCore

enum DividerCursorState: Equatable {
    case none
    case vertical
    case horizontal
}

/// The main editor view, with event-driven Metal presentation.
package final class EditorNSView: MTKView {
    package var encoder: OutboundActionEncoding

    /// Command dispatcher owning frame metadata.
    package let dispatcher: CommandDispatcher

    /// CoreText-based renderer.
    package let coreTextRenderer: CoreTextMetalRenderer

    /// Narrow drawable acquisition seam. Production leaves this nil and takes a new drawable from
    /// the view's CAMetalLayer for each presentation; tests may inject nil without retaining a drawable.
    package var drawableProvider: (() -> CAMetalDrawable?)?

    /// Sole owner of the primary font and per-span font families.
    package let fontManager: FontManager

    /// Editor-scoped backing references for semantic content and theme.
    package var editorInput: EditorHostInput?

    /// Notifies SwiftUI app state when the NSWindow enters or exits full-screen mode.
    package var onFullScreenChanged: ((Bool) -> Void)?

    /// Called when the view moves to a display with a different backing scale factor.
    package var onScaleFactorChanged: ((CGFloat) -> Void)?

    /// Notifies SwiftUI of the native title extent and the window controls' frame.
    package var onTitleBarMeasured: ((NativeTitleBarGeometry) -> Void)?

    /// Tracks BEAM responsiveness and handles Ctrl-G recovery.
    package var recoveryManager: RecoveryManager?

    var trackingArea: NSTrackingArea?

    /// A native Ctrl-primary click has a primary AppKit release, but is a secondary Minga gesture.
    var controlClickIsSecondary = false

    /// Local input identity and press ownership prevent a gesture started on one
    /// BEAM connection from sending its drag or release to another.
    var inputConnectionGeneration: UInt64 = 0
    var inputEnabled = true
    /// Until the first commit, only grid and foreground facts can cross the new transport.
    private var handshakeEncoder: OutboundActionEncoding?
    private var gridEncoder: OutboundActionEncoding { handshakeEncoder ?? encoder }
    var leftMousePressActive = false
    var rightMousePressActive = false
    var middleMousePressActive = false
    var consumeLeftGestureTail = false
    var consumeRightGestureTail = false
    var consumeMiddleGestureTail = false

    /// IME composition state (marked text tracking).
    var imeComposition = IMEComposition()
    struct IMECommitTarget: Equatable {
        let connectionGeneration: UInt64
        let windowID: UInt16?
        let contentEpoch: UInt32?
        let focusOwner: Wire.FocusOwner?
        let minibufferMode: MinibufferMode?
        let minibufferGeneration: UInt32?
        let documentPresentation: UInt64?
        let peekWindowID: UInt16?
        let peekComposerToken: String?
        let parentComposerPresentation: UInt64?
        let questionOffer: UInt64?
        let questionStep: UInt8?
        let questionEditing: Bool
        let actMenuOfferID: UInt64?
        let tasksKeyOrigin: TasksKeyOrigin?
    }
    var imeCommitTarget: IMECommitTarget?
    var textInputCallbacksSuppressed = false
    enum TasksKeyOrigin: Equatable {
        case drawer(UInt64, targetVisible: Bool)
        case menu(UInt64, targetVisible: Bool)

        var withoutAuthority: Self {
            switch self {
            case .drawer: .drawer(0, targetVisible: false)
            case .menu(let offer, _): .menu(offer, targetVisible: false)
            }
        }
    }
    var heldTasksKeys: Set<UInt16> = []
    var heldReviewKeys: Set<UInt16> = []
    struct TasksKeyEvent {
        let origin: TasksKeyOrigin?
    }
    var tasksKeyEvent: TasksKeyEvent?
    weak var keyDeliveryHandoff: ProtocolEventHandoff?
    var keyCaptureConnectionGeneration: UInt64?

    var presentedActMenuGeometry: PresentedEditorGeometry? { editorPresentation?.geometry }

    /// Controlled NSTextInputContext seam for native input-routing tests.
    package var inputMethodEventHandlerForTesting: ((NSEvent) -> Bool)?

    /// Cell dimensions in points (used for mouse → cell coordinate mapping).
    package var cellWidth: CGFloat { fontManager.cellWidth }
    package var cellHeight: CGFloat { CGFloat(fontManager.cellHeight) }

    /// Track last reported cell position to avoid flooding the Port with
    /// redundant mouse move events.
    var lastMoveRow: Int16 = -1
    var lastMoveCol: Int16 = -1
    var lastMoveModifiers: UInt8 = 0
    var lastPointerPoint: NSPoint?

    /// Gutter hover state used for fold chevron visibility, range highlight, and twist owner tooltip.
    var isMouseInGutter: Bool = false
    var gutterHoverWindowId: UInt16?
    var gutterHoverRowIndex: Int?
    var ribbonHoverToolTip: String?

    /// Current resize cursor pushed for split divider hover or drag.
    var dividerCursorState: DividerCursorState = .none

    /// The closed fold capsule under the pointer, in view points, as the last presented frame drew it. Local presentation
    /// only: it tints the capsule and shows the pointing hand, and a slide, a pointer exit or a reset drops it.
    var hoveredFoldCapsule: CGRect?
    /// Whether the pointing hand for a hovered capsule is pushed.
    var foldCapsuleCursorActive = false

    /// Whether the BEAM currently reports a navigable go-to-definition symbol
    /// under the pointer (Cmd+hover, #2630). Drives the pointing-hand cursor.
    var linkCursorActive = false
    var sentCommandHover = false
    static let commandHoverModifier = KeyPressIdentity.modifierBits(from: .command)

    /// Last observed Command-key state, so `flagsChanged` only re-sends a motion
    /// event when Cmd is pressed or released (not for other modifier changes).
    var lastCommandHeld = false

    /// Divider direction captured at mouse-down so drag keeps the resize cursor.
    var dividerDragState: DividerCursorState = .none

    /// Text-selection drag tracking. AppKit can report tiny drags during a normal click, so buffer drags only start after the pointer crosses a small native threshold.
    var leftMouseDownPoint: NSPoint?
    var textGestureWindows: [UInt8: UInt16] = [:]
    var lastTextHover: EditorTextTarget?
    var lastTextHoverModifiers: UInt8 = 0
    var leftMouseDragStarted: Bool = false
    let textDragThreshold: CGFloat = 4.0

    /// Whether the ready event has been sent to the BEAM. Deferred until
    /// setFrameSize so we send the actual window dimensions, not hardcoded defaults.
    private var readySent = false
    /// Pending reset-probe connection epoch to attach to the next `ready` event.
    private var pendingReadyEpoch: UInt32?

    // MARK: - Live-resize presentation (#2655)

    /// Pending-grid bookkeeping for a live window-edge drag. While a drag is in motion we
    /// keep presenting the last committed frame cropped top-left (the renderer anchors content
    /// in pixel space and fills the grown region with the editor background) and defer the
    /// re-layout to the trailing edge, so the BEAM does one committed re-layout instead of one
    /// per resize event. The state machine is a pure value type for testability; the field is
    /// internal (not private) so integration tests can seed a pending grid and pin the
    /// exactly-once flush behavior of the wiring.
    package var resizeBookkeeping = LiveResizeBookkeeping()

    /// Trailing-edge flush scheduled during a live resize. Cancelled/rescheduled on each resize
    /// frame and flushed immediately at `viewDidEndLiveResize`. Structured concurrency (not a
    /// `DispatchWorkItem`) so the closure is provably main-actor isolated (macOS AGENTS.md).
    /// Internal for the same test-seam reason as `resizeBookkeeping`.
    package var resizeDebounceTask: Task<Void, Never>?

    private static let resizeDebounceConfig = LiveResizeDebounce.Config.liveResize

    /// Whether macOS has put the displays to sleep. BEAM state may keep changing,
    /// but the Metal surface must not schedule GPU work until screens wake.
    var isScreenAsleep = false

    private enum RedrawDemand {
        case clean
        case requested
        case waitingForCapacity(since: CFTimeInterval)
        case parkedAfterFailure
    }

    private enum RedrawWakeup {
        case none
        case appKit
        case drawing
        case retry(Task<Void, Never>)
        case boundary
    }

    /// The revision names the current committed snapshot plus local presentation, not an attempt.
    /// Wakeups never capture either; draw selects the latest state when it takes a turn.
    private var redrawRevision: UInt64 = 0
    private var redrawDemand = RedrawDemand.clean
    private var redrawWakeup = RedrawWakeup.none
    private var retriedRefusal = false
    private var drewThisInterval = false
    /// The core repeats the last processed input on later frames, including pointer updates.
    /// Only the first editor commit echoing the latest accepted key can use an early turn.
    /// A chrome-only commit is not evidence the key is done, but intervening input is.
    private var pendingKeyEcho: UInt32?
    private var observedRedrawRevision: UInt64?
    private var presentationObservationTask: Task<Void, Never>?
    private var canRecoverMissingObservation = true
    package var presentationObservationClock: any Clock<Duration> = ContinuousClock()
    private var presentationAvailable = false
    private var presentationAvailabilityEpoch: UInt64 = 0
    private var presentationScale: CGFloat?
    private var redrawDisplayLink: CADisplayLink?

    /// A manual display host may supply its own boundary through `presentationBoundaryReached()`.
    package typealias RedrawDisplayLinkFactory = @MainActor (NSWindow, NSObject, Selector) -> CADisplayLink?
    private let makeRedrawDisplayLink: RedrawDisplayLinkFactory?

    @MainActor
    private final class RedrawBoundaryTarget: NSObject {
        weak var view: EditorNSView?

        init(view: EditorNSView) { self.view = view }

        @objc func tick(_ link: CADisplayLink) {
            guard let view else {
                link.invalidate()
                return
            }
            guard link === view.redrawDisplayLink else { return }
            view.presentationBoundaryReached()
        }
    }

    /// Multiplier applied to system cursor blink timing under thermal or low-power pressure. A value of 0 keeps the cursor solid.
    var cursorBlinkMultiplier: UInt64 = 1

    /// Last viewport top used for scroll indicator change detection.
    var lastViewportTopForScroll: CGFloat?

    private struct GridDimensions {
        let cols: UInt16
        /// Content rows-that-fit at the current presentation metrics: one floor of
        /// content pixels by the spaced cell height (ADR-0001). This is the value
        /// reported on the wire and the value the BEAM lays out in; there is no
        /// separate unspaced "raw" row count anymore.
        let rows: UInt16
        /// Columns at the end of every pane's text area that the gutter margins cover, so the
        /// BEAM wraps each pane's text that much short of its edge (`GridFit.textInsetColumns`).
        let textInset: UInt8
    }

    /// The text inset last reported to the BEAM, so a font change that keeps the grid still reports a new inset.
    private var reportedTextInset: UInt8 = 0

    /// View-owned AppKit focus and overlay key-routing policy.
    package private(set) lazy var focusPolicy = EditorFocusPolicy(editorView: self)

    /// Window currently registered for key/resign notifications.
    private weak var observedWindow: NSWindow?

    /// Chat chrome leaves a transparent aperture over this same input/render surface.
    var agentChatVisible: Bool { focusPolicy.agentOverlayVisible }
    package private(set) var agentPromptPlacement: AgentPromptPlacement?
    var agentPromptPlacementOwner: ObjectIdentifier?
    var lastPromptFit: OutboundAction?
    private struct ReportedPaneRowFit: Equatable {
        let generation: UInt64
        let cols: UInt16
        let rows: UInt16
        let showsLabel: Bool
        let measuredRows: UInt16
    }
    private var lastPaneRowFits: [UInt16: ReportedPaneRowFit] = [:]
    var promptScrollAccumulator = ScrollAccumulator()

    /// Installs discardable physical placement; no draft or responder ownership moves.
    package func setAgentPromptPlacement(_ placement: AgentPromptPlacement?, owner: ObjectIdentifier) {
        if placement == nil, agentPromptPlacementOwner != owner { return }
        agentPromptPlacementOwner = placement == nil ? nil : owner
        guard placement != agentPromptPlacement else { return }
        agentPromptPlacement = placement
        layer?.isOpaque = placement == nil && !agentChatVisible
        lastPromptFit = nil
        invalidatePresentationGeometry()
    }

    private func reportAgentPromptFit(snapshot: CommittedEditorSnapshot) {
        guard let placement = agentPromptPlacement,
              snapshot.surface(for: 65534) != nil,
              let generation = snapshot.metadata.textPresentations[65534],
              let action = placement.fit(
                cellWidth: cellWidth,
                rowPitch: cellHeight * CGFloat(snapshot.frameState.lineSpacing),
                generation: generation,
                proportional: PromptProportionalMetrics.measure(rectWidth: placement.rect.width)
              ),
              action != lastPromptFit else { return }
        if encoder.send(action) == .accepted { lastPromptFit = action }
    }

    func paneGeometryProjection(for snapshot: CommittedEditorSnapshot) -> ConversationPaneGeometry? {
        let rowPitch = cellHeight * CGFloat(snapshot.frameState.lineSpacing)
        guard cellWidth > 0, rowPitch > 0, snapshot.frameState.cols > 0, snapshot.frameState.rows > 0 else { return nil }
        return ConversationPaneGeometry(
            cellWidth: cellWidth,
            rowPitch: rowPitch,
            columns: snapshot.frameState.cols,
            rows: snapshot.frameState.rows,
            verticalSeparators: snapshot.metadata.verticalSeparators,
            horizontalSeparators: snapshot.metadata.horizontalSeparators
        )
    }

    func paneContentFrame(for surface: PresentedWindowSurface, snapshot: CommittedEditorSnapshot) -> CGRect {
        let hasHeader = surface.content.fileIdentity?.showsLabel == true
        let rowPitch = effectiveCellHeight > 0 ? effectiveCellHeight : CGFloat(fontManager.cellHeight) * CGFloat(snapshot.frameState.lineSpacing)
        if let geo = paneGeometryProjection(for: snapshot), bounds.width > 0, bounds.height > 0 {
            let scale = window?.backingScaleFactor ?? 2.0
            let paneFrame = geo.frame(for: surface.paneGeometry.totalRect, viewport: bounds.size, displayScale: scale)
            return geo.splitHeaderFrames(for: paneFrame, hasHeader: hasHeader).contentFrame
        }
        let headerH: CGFloat = hasHeader && surface.paneGeometry.totalRect.row == surface.paneGeometry.textRect.row ? PaneHeaderMetrics.height : 0
        let total = surface.paneGeometry.totalRect
        let top = CGFloat(surface.paneGeometry.textRect.row) * rowPitch + headerH
        return CGRect(
            x: CGFloat(total.col) * cellWidth,
            y: top,
            width: CGFloat(total.width) * cellWidth,
            height: max(0, CGFloat(total.height) * rowPitch - headerH)
        )
    }

    private func reportPaneRowFits(snapshot: CommittedEditorSnapshot) {
        guard let geo = paneGeometryProjection(for: snapshot), bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.backingScaleFactor ?? 2.0
        var activeIDs: Set<UInt16> = []
        for surface in snapshot.surfaces {
            guard surface.windowId != 65_534, surface.content.fileIdentity != nil else { continue }
            let showsLabel = surface.content.fileIdentity?.showsLabel == true
            let paneFrame = geo.frame(for: surface.paneGeometry.totalRect, viewport: bounds.size, displayScale: scale)
            let contentFrame = geo.splitHeaderFrames(for: paneFrame, hasHeader: showsLabel).contentFrame
            let measured = UInt16(clamping: geo.bodyRowCapacity(for: contentFrame))
            guard measured > 0 else { continue }
            let allocatedCols = surface.paneGeometry.contentRect.width
            let allocatedRows = surface.paneGeometry.contentRect.height
            let generation = surface.content.accessibilityGeneration
            activeIDs.insert(surface.windowId)
            let previous = lastPaneRowFits[surface.windowId]
            let shouldReport = showsLabel || measured != allocatedRows || previous?.showsLabel == true
            guard shouldReport else { continue }
            let candidate = ReportedPaneRowFit(
                generation: generation, cols: allocatedCols, rows: allocatedRows,
                showsLabel: showsLabel, measuredRows: measured
            )
            guard previous != candidate else { continue }
            if encoder.send(.paneRowFit(windowID: surface.windowId, generation: generation, rows: measured)) == .accepted {
                lastPaneRowFits[surface.windowId] = candidate
            }
        }
        lastPaneRowFits = lastPaneRowFits.filter { activeIDs.contains($0.key) }
    }

    /// File drops, inline object capsules and their pointer state (#5297); the logic is in `EditorNSView+InlineObjects.swift`.
    var inlineObjectState = EditorInlineObjectState()

    /// Status bar state from the BEAM. Used by the space leader key-chord logic to decide whether SPC is typed text or a leader key.
    package var statusBarState: StatusBarState?

    /// Short-lived local prediction that the BEAM is about to enter a text-input mode.
    /// The status bar update is authoritative, but it arrives asynchronously after Vim-normal keys that enter insert-like input.
    /// Without this guard, a fast `i` then `set :` sequence can still see NORMAL on the Swift side and treat the space as a leader chord instead of literal text.
    var optimisticTextInputMode: Bool = false

    /// Token used to expire stale optimistic text-input predictions without racing newer predictions.
    var optimisticTextInputModeToken: UInt64 = 0

    /// Maximum time to trust the local text-input prediction if the BEAM has not confirmed it through the status bar yet.
    let optimisticTextInputModeTimeoutMs: Int = 500

    // MARK: - Space leader key-chord state

    /// Phase of the current SPC press. `SpaceLeaderChord` decides chord versus space; this view only performs its effects.
    var spaceLeader = SpaceLeaderChord()

    // MARK: - Cursor blink

    /// Whether the cursor is currently visible in the blink cycle.
    /// The Metal renderer ANDs this with the committed window content's
    /// `cursorVisible` to determine whether to draw the cursor.
    public private(set) var cursorBlinkVisible: Bool = true

    /// Whether Minga config allows blinking the editor cursor.
    private var cursorBlinkEnabled: Bool = true

    /// The async task driving the blink timer. Cancelled on focus loss,
    /// cursor hide, or dealloc.
    private var blinkTask: Task<Void, Never>?

    /// Task observing accessibility display options changes.
    var accessibilityTask: Task<Void, Never>?

    /// Stable virtual accessibility elements keyed by core, pane, and buffer lifetime.
    var accessibilityPaneCache: [EditorAccessibilityIdentity: EditorPaneAccessibilityElement] = [:]
    var mingaCursorButtons: [String: NSButton] = [:]
    let accessibilityElementsSnapshot = AccessibilityElementsSnapshot()
    var accessibilityProjections: [EditorAccessibilityProjection] = []
    var accessibilityProjectionKey: AccessibilityProjectionKey?
    var lastAccessibilityIdentities: Set<EditorAccessibilityIdentity> = []
    var lastAccessibilitySelections: [EditorAccessibilityIdentity: String] = [:]
    var lastAccessibilityActiveIdentity: EditorAccessibilityIdentity?

    /// Task observing system scroller style changes.
    var scrollerStyleTask: Task<Void, Never>?

    package var savesFrameInApplicationPreferences = true

    package init(encoder: OutboundActionEncoding, dispatcher: CommandDispatcher,
         coreTextRenderer: CoreTextMetalRenderer, fontManager: FontManager,
         reduceMotionEnabled: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
         makeRedrawDisplayLink: RedrawDisplayLinkFactory? = nil) {
        self.encoder = encoder
        self.dispatcher = dispatcher
        self.coreTextRenderer = coreTextRenderer
        self.fontManager = fontManager
        self.makeRedrawDisplayLink = makeRedrawDisplayLink
        super.init(frame: .zero, device: coreTextRenderer.device)

        // AppKit draws on invalidation; do not run MTKView's continuous draw loop.
        isPaused = true
        enableSetNeedsDisplay = true

        // The renderer copies a completed offscreen candidate into the drawable
        // only after the candidate render succeeds, so drawable blits must be enabled.
        colorPixelFormat = .bgra8Unorm_srgb
        framebufferOnly = false
        layer?.isOpaque = true
        (layer as? CAMetalLayer)?.maximumDrawableCount = CoreTextMetalRenderer.maximumDrawableCount

        coreTextRenderer.setCursorAnimationReduceMotionDisabled(reduceMotionEnabled)
        coreTextRenderer.onNativePresentationFailure = { [weak dispatcher] frame, outcome in
            dispatcher?.nativePresentationFailed(frame: frame, outcome: outcome)
        }
        coreTextRenderer.onPresentationCapacityAvailable = { [weak self] in
            self?.presentationCapacityAvailable()
        }
        dispatcher.onFrameReady = { [weak self] in
            self?.committedPresentationChanged()
        }
        scrollAnimationsReduceMotionDisabled = reduceMotionEnabled
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Not implemented") }

    isolated deinit {
        inlineObjectState.previewTimer?.cancel()
        if let monitor = inlineObjectState.previewKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        redrawDisplayLink?.invalidate()
        if case .retry(let task) = redrawWakeup { task.cancel() }
        presentationObservationTask?.cancel()
        thumbDragWatchTask?.cancel()
        blinkTask?.cancel()
    }

    /// Cleans up blink timer and accessibility observer.
    /// Called from viewDidMoveToWindow when window is nil (view removed).
    private func cleanupBlinkResources() {
        blinkTask?.cancel()
        blinkTask = nil
        accessibilityTask?.cancel()
        accessibilityTask = nil
    }

    /// Cleans up window-bound observers and monitors.
    private func cleanupWindowResources() {
        suspendPresentation(reason: .hidden)
        cleanupBlinkResources()
        cancelThumbDragWithFlush()
        resetSmoothScrollState()
        foldTransition = nil
        // A pushed pointing hand must not outlive the window it was pushed for.
        setFoldCapsuleHover(nil)
        dismissInlineObjectPreview()
        scrollerStyleTask?.cancel()
        scrollerStyleTask = nil
        scrollIndicatorDragOffset = nil
        scrollIndicatorTarget = nil
        isDraggingScrollIndicator = false
        applySpaceLeader(spaceLeader.cancel())
        cancelResizeFlushTask()
        // Unlike the thumb drag above (always flushed), a pending resize is deliberately
        // discarded here: the window is being torn down, so there is no surface left for
        // the BEAM to lay out.
        resizeBookkeeping = LiveResizeBookkeeping()
        dividerDragState = .none
        setDividerCursorState(.none)
        removeWindowObservers()
        focusPolicy.detach()
        accessibilityElementsSnapshot.writeFocus(nil)
    }

    package override var acceptsFirstResponder: Bool { true }
    package override var isFlipped: Bool { true }

    // MARK: - Cursor blink control

    /// Resets the cursor to visible and restarts the blink cycle.
    /// Called on keystrokes, cursor movement, and focus gain.
    func resetCursorBlink() {
        stopCursorBlink()

        guard presentationAvailable, window?.isKeyWindow == true, cursorBlinkEnabled else { return }

        // Don't blink when Accessibility > Reduce Motion is on.
        guard !SystemBlinkTiming.blinkingDisabled else { return }

        // A multiplier of 0 means resource pressure has disabled cursor blinking.
        guard cursorBlinkMultiplier > 0 else { return }

        let timing = SystemBlinkTiming.system.scaled(by: cursorBlinkMultiplier)

        // If on-period is 0, the user has disabled cursor blink system-wide.
        guard timing.onDuration > 0 else { return }

        blinkTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: timing.onDuration)
                guard !Task.isCancelled else { break }
                self?.setCursorBlinkVisible(false)
                try? await Task.sleep(nanoseconds: timing.offDuration)
                guard !Task.isCancelled else { break }
                self?.setCursorBlinkVisible(true)
            }
        }
    }

    /// Applies the committed cursor motion setting without re-invalidating an unchanged value.
    package func setCursorAnimationEnabled(_ enabled: Bool) {
        guard coreTextRenderer.cursorAnimateConfigEnabled != enabled else { return }
        coreTextRenderer.setCursorAnimateConfigEnabled(enabled)
        invalidateLocalPresentation()
    }

    /// Enables or disables editor cursor blinking from Minga config.
    package func setCursorBlinkEnabled(_ enabled: Bool) {
        cursorBlinkEnabled = enabled
        if enabled {
            resetCursorBlink()
        } else {
            stopCursorBlink()
        }
    }

    /// Stops the blink timer and shows the cursor as solid.
    /// Called on focus loss and when the cursor is hidden (minibuffer active).
    func stopCursorBlink() {
        blinkTask?.cancel()
        blinkTask = nil
        setCursorBlinkVisible(true)
    }

    private func setCursorBlinkVisible(_ visible: Bool) {
        guard cursorBlinkVisible != visible else { return }
        cursorBlinkVisible = visible
        if let snapshot = dispatcher.committedEditorSnapshot,
           snapshot.activeSurface?.content.cursorVisible == true ||
           (agentPromptPlacement != nil && snapshot.content(for: 65534)?.cursorVisible == true) {
            invalidateLocalPresentation()
        }
    }

    /// Pauses Metal rendering and cursor blinking while the screens are asleep.
    package func pauseForScreenSleep() {
        isScreenAsleep = true
        refreshPresentationAvailability()
    }

    /// Resumes Metal rendering after screen wake and exposes the latest frame.
    package func resumeAfterScreenWake() {
        isScreenAsleep = false
        refreshPresentationAvailability()
    }

    /// Applies the current macOS low power and thermal policy to cursor blinking.
    package func applyPowerThermalPolicy(lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState) {
        let policy = PowerThermalPolicy.policy(lowPowerMode: lowPowerMode, thermalState: thermalState)
        guard cursorBlinkMultiplier != policy.cursorBlinkMultiplier else { return }
        cursorBlinkMultiplier = policy.cursorBlinkMultiplier
        resetCursorBlink()
    }

    /// Starts observing Accessibility display option changes so the blink
    /// timer responds to live Reduce Motion toggles. Idempotent: only
    /// registers once (guards against repeated viewDidMoveToWindow calls).
    private func observeAccessibilityChanges() {
        guard accessibilityTask == nil else { return }
        accessibilityTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) {
                guard let self else { return }
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                self.coreTextRenderer.setCursorAnimationReduceMotionDisabled(reduceMotion)
                if self.scrollAnimationsReduceMotionDisabled != reduceMotion {
                    self.scrollAnimationsReduceMotionDisabled = reduceMotion
                    self.invalidateLocalPresentation()
                }
                if reduceMotion {
                    self.endFoldTransition()
                    // Flush a held thumb drag. Stop animations, but don't move the in-bounds
                    // trackpad position merely because its edge spring can no longer animate.
                    self.cancelThumbDragWithFlush()
                    self.stopScrollMotionForReduceMotion()
                }
                if SystemBlinkTiming.blinkingDisabled {
                    self.stopCursorBlink()
                } else {
                    self.resetCursorBlink()
                }
            }
        }
    }

    // MARK: - Rendering

    /// Presentation offset from the committed anchor. Positive shifts content up/left.
    var scrollPixelOffset = CGPoint(x: 0, y: 0)

    /// Client-only boundary elasticity applied when the target pane is already
    /// at the top or bottom of the committed overscan range.
    var scrollElasticOffsetY: CGFloat = 0

    /// Raw accumulated overscroll pull (px) feeding the asymptotic rubber-band curve (AC2).
    var scrollElasticRawDistance: CGFloat = 0

    /// Presentation-only easing of discrete-wheel ticks.
    var scrollSettleAnimator = PresentationScrollAnimator()

    /// Presentation-only spring-back of the rubber-band elastic offset on release (AC2).
    var scrollElasticAnimator = PresentationScrollAnimator()

    /// Window whose committed anchor the discrete-wheel animation reconciles against.
    var scrollSettleWindowId: UInt16?

    /// Pane owning the precise vertical remainder in `scrollAccumulator`. It can outlive
    /// finger lift, momentum, and acknowledgement of the whole rows. It never drives draws.
    var scrollTrackpadWindowId: UInt16?

    /// The visible remainder while selection-time precise input accumulates separately.
    var trackpadRemainderDuringSelection: CGFloat?

    /// Contiguous runs of accepted rows that were not predicted during selection. Both
    /// endpoints use the owning pane's normal row identities and acknowledgement fences.
    struct HiddenTrackpadRows {
        var before: PendingVerticalScroll?
        var through: PendingVerticalScroll
        let entryFraction: CGFloat
        var visibleMotion: ClampedTrackpadMotion?
    }
    var hiddenTrackpadRows: [UInt16: [HiddenTrackpadRows]] = [:]

    /// Composition of the visible samples after one hidden run, in resident rows.
    /// Translating and clamping again translates both endpoints of the previous clamp.
    struct ClampedTrackpadMotion {
        private var delta: CGFloat = 0
        private var bounds: ClosedRange<CGFloat>

        init(bounds: ClosedRange<CGFloat>) {
            self.bounds = bounds
        }

        mutating func advance(by rows: CGFloat, in limits: ClosedRange<CGFloat>) {
            delta += rows
            let lower = min(max(bounds.lowerBound + rows, limits.lowerBound), limits.upperBound)
            let upper = min(max(bounds.upperBound + rows, limits.lowerBound), limits.upperBound)
            bounds = lower...upper
        }

        func applied(to rank: CGFloat) -> CGFloat {
            min(max(rank + delta, bounds.lowerBound), bounds.upperBound)
        }
    }

    /// Window whose rubber-band spring-back (AC2) is in flight. Like `scrollSettleWindowId`, it
    /// outlives the live gesture so the renderer keeps applying the elastic offset to that pane
    /// after `scrollTargetWindowId` has been released.
    var scrollElasticWindowId: UInt16?

    /// One immutable snapshot of the pane and effective offset used by both drawing and pointer normalization.
    package typealias LocalScrollPresentation = EditorLocalPresentationTransform

    /// The editor presentation visible to interaction and accessibility code. Metal promotes the exact presentation after presentation; committed-but-unpresented values are draw inputs only.
    var editorPresentation: VisibleEditorPresentation? {
        dispatcher.visibleEditorPresentation
    }

    /// The editor snapshot visible to interaction and accessibility code. Metal promotes the exact snapshot after presentation; committed-but-unpresented snapshots are draw inputs only.
    var editorPresentationSnapshot: CommittedEditorSnapshot? {
        editorPresentation?.snapshot
    }

    var visibleLocalScrollPresentation: LocalScrollPresentation? {
        editorPresentation?.localTransform
    }

    func interactionContent(windowId: UInt16) -> CommittedWindow? {
        editorPresentationSnapshot?.content(for: windowId)
    }

    /// The local scroll presentation for this frame or input event.
    /// The gesture target can be nil while a stationary remainder or an animation is visible.
    var localScrollPresentation: LocalScrollPresentation? {
        let presentation = Self.localScrollPresentation(
            targetWindowId: scrollTargetWindowId,
            thumbDragWindowId: thumbDragSession?.windowId,
            settleWindowId: scrollSettleWindowId ?? scrollTrackpadWindowId ?? scrollHorizontalWindowId,
            elasticWindowId: scrollElasticWindowId,
            scrollPixelOffset: scrollPixelOffset,
            scrollElasticOffsetY: scrollElasticOffsetY
        )
        guard let presentation, presentation.offset.x != 0,
              isSelectionDragActive || presentation.windowId != scrollHorizontalWindowId else { return presentation }
        return LocalScrollPresentation(windowId: presentation.windowId, offset: CGPoint(x: 0, y: presentation.offset.y))
    }

    /// Resolves the pane that owns the presentation offset, preferring the live trackpad
    /// gesture target, then the thumb-drag pane, then the settling window, then the elastic
    /// spring-back window. Trackpad and thumb-drag are mutually exclusive (a thumb drag holds
    /// the mouse button, a trackpad gesture does not), so their order relative to each other is
    /// immaterial; both must win over settle/elastic. Pure for testability.
    package nonisolated static func presentationScrollWindowId(targetWindowId: UInt16?, thumbDragWindowId: UInt16?, settleWindowId: UInt16?, elasticWindowId: UInt16?) -> UInt16? {
        targetWindowId ?? thumbDragWindowId ?? settleWindowId ?? elasticWindowId
    }

    /// Resolves the exact owner and effective offset shared by drawing and pointer normalization.
    package nonisolated static func localScrollPresentation(
        targetWindowId: UInt16?,
        thumbDragWindowId: UInt16?,
        settleWindowId: UInt16?,
        elasticWindowId: UInt16?,
        scrollPixelOffset: CGPoint,
        scrollElasticOffsetY: CGFloat
    ) -> LocalScrollPresentation? {
        guard let windowId = presentationScrollWindowId(
            targetWindowId: targetWindowId,
            thumbDragWindowId: thumbDragWindowId,
            settleWindowId: settleWindowId,
            elasticWindowId: elasticWindowId
        ) else { return nil }
        let elasticOffsetY = elasticWindowId == windowId ? scrollElasticOffsetY : 0
        return LocalScrollPresentation(
            windowId: windowId,
            offset: CGPoint(x: scrollPixelOffset.x, y: scrollPixelOffset.y + elasticOffsetY)
        )
    }

    /// System Reduce Motion state, which disables all presentation scroll animations (AC4).
    var scrollAnimationsReduceMotionDisabled = false

    /// The fold opening or closing in one window, or nil. Frontend-local and discardable: ending it shows the committed frame.
    package private(set) var foldTransition: FoldTransition?

    /// The content each window drew last, which a newly committed content is compared with to find a fold that opened or closed.
    var foldWatchedContents: [UInt16: CommittedWindow] = [:]

    /// Whether presentation scroll animations may run. Mirrors the cursor-animation
    /// accessibility check: Reduce Motion turns every animation into an instant snap.
    var scrollAnimateEnabled: Bool { !scrollAnimationsReduceMotionDisabled }

    /// Horizontal gesture-end settle duration.
    static let horizontalScrollSettleDuration: CFTimeInterval = 0.10
    /// Rubber-band spring-back duration on release (AC2).
    static let scrollElasticSpringBackDuration: CFTimeInterval = 0.35
    /// Eased discrete-wheel tick duration (AC3).
    static let scrollDiscreteTickDuration: CFTimeInterval = 0.12
    /// Rubber-band asymptote, in cells (AC2: about 3-4 cells of pull).
    static let scrollElasticLimitCells: CGFloat = 3.5

    /// Window receiving live trackpad input.
    /// Nil means the event location did not resolve to a scrollable editor window, so fractional offset is disabled instead of shifting every pane.
    var scrollTargetWindowId: UInt16?

    /// Active scrollbar thumb-drag over a resident pane (#2665), or nil. The session is the single
    /// owner of the drag's gate, target, throttle bookkeeping, release baselines, and reconcile
    /// watchdog; this view only translates its per-frame `Outcome` into encoder sends, the
    /// presentation offset, and redraw scheduling. Non-nil only for a resident pane: windowed panes
    /// keep the round-trip `sendScrollToLine` path (`thumbDragSession` stays nil). It outlives the
    /// button-held phase until the BEAM's echo-marked commit reaches the target or an authoritative interrupt or watchdog fires.
    var thumbDragSession: ThumbDragSession?
    var thumbDragWatchTask: Task<Void, Never>?
    package var thumbDragClock: any Clock<Duration> = ContinuousClock()
    package var thumbDragNow: @MainActor () -> CFTimeInterval = { CACurrentMediaTime() }
    package var thumbDragButtonIsHeld: @MainActor () -> Bool = { NSEvent.pressedMouseButtons & 0x1 != 0 }
    /// The pane and coordinate basis at press, not the lease (which follows the display).
    struct ScrollIndicatorTarget {
        let windowID: UInt16
        let generation: UInt64
        let visualBasis: ThumbDragSession.Committed?
    }
    var scrollIndicatorTarget: ScrollIndicatorTarget?

    /// Input routing survives finger lift so momentum can continue in the same pane.
    struct TrackpadGesture {
        enum Axis { case undecided, vertical, horizontal }

        let windowId: UInt16?
        var fingersLifted = false
        private(set) var axis: Axis = .undecided
        private var travel = CGPoint.zero
        private var signedMotion = CGPoint.zero

        init(windowId: UInt16?) {
            self.windowId = windowId
        }

        mutating func lockDeltas(x: CGFloat, y: CGFloat) -> CGPoint {
            if axis == .undecided {
                travel.x += abs(x)
                travel.y += abs(y)
                signedMotion.x += x
                signedMotion.y += y
                guard max(travel.x, travel.y) >= 4 else { return .zero }
                axis = travel.y >= travel.x ? .vertical : .horizontal
                return axis == .vertical ? CGPoint(x: 0, y: signedMotion.y) : CGPoint(x: signedMotion.x, y: 0)
            }
            return axis == .vertical ? CGPoint(x: 0, y: y) : CGPoint(x: x, y: 0)
        }
    }

    var trackpadGesture: TrackpadGesture?
    var scrollHorizontalWindowId: UInt16?
    /// Pane switches change the visual owner, not the accepted input still awaiting an echo.
    var pendingHorizontalPans: [UInt16: HorizontalScrollPrediction] = [:]
    /// Highest acknowledged or locally accepted sequence, retained across prediction resets.
    var horizontalPanSequence: UInt32 = 0
    var scrollHorizontalAnimator = PresentationScrollAnimator()

    struct PendingVerticalScroll: Sendable, Equatable {
        let seq: UInt32
        var anchorLine: UInt32
        var anchorOffset: UInt16
        var anchorRowID: UInt64
        var bufferSequence: UInt64
        var authoritativeScrollSeq: UInt64
        var foldGeneration: UInt32
        var contentEpoch: UInt32
        /// Unacknowledged `(seq, deltaRows)` batches emitted in windowed fallback mode (`target == nil`).
        var windowedFallbackBatches: [(seq: UInt32, deltaRows: Int)]

        static func == (lhs: PendingVerticalScroll, rhs: PendingVerticalScroll) -> Bool {
            lhs.seq == rhs.seq
                && lhs.anchorLine == rhs.anchorLine
                && lhs.anchorOffset == rhs.anchorOffset
                && lhs.anchorRowID == rhs.anchorRowID
                && lhs.bufferSequence == rhs.bufferSequence
                && lhs.authoritativeScrollSeq == rhs.authoritativeScrollSeq
                && lhs.foldGeneration == rhs.foldGeneration
                && lhs.contentEpoch == rhs.contentEpoch
                && lhs.windowedFallbackBatches.count == rhs.windowedFallbackBatches.count
                && zip(lhs.windowedFallbackBatches, rhs.windowedFallbackBatches).allSatisfy {
                    $0.seq == $1.seq && $0.deltaRows == $1.deltaRows
                }
        }
    }

    /// Pending unacknowledged vertical scroll targets keyed by window ID.
    var pendingVerticalScrolls: [UInt16: PendingVerticalScroll] = [:]
    /// Highest vertical scroll intent sequence sent on this BEAM connection.
    var verticalScrollSequence: UInt32 = 0
    /// Signed wheel direction (+1 down, -1 up, 0 neutral) per window for `NoBackstep`.
    var verticalScrollDirections: [UInt16: Int] = [:]

    func noteAcceptedKeyForEarlyPresentation(_ sequence: UInt32) {
        pendingKeyEcho = sequence
    }

    func retireEarlyKeyOffer() {
        pendingKeyEcho = nil
    }

    private func committedPresentationChanged() {
        let echoesKey = pendingKeyEcho == dispatcher.lastCommittedInputSeq
        if echoesKey {
            pendingKeyEcho = nil
            revealCursorAtTrackpadRest()
        }
        if let reason = presentationPreflightDiscardReason() {
            if presentationAvailable { suspendPresentation(reason: reason) }
            else if window != nil { discardPresentationSample(reason) }
            // An unattached view may be waiting for its first exposure. Its committed editor
            // frame can still present when mounted, so don't terminate its presentation evidence.
            invalidateLocalPresentation()
        } else if presentationAvailable {
            invalidateLocalPresentation()
            // Take the posted request now if eligible. AppKit can still deliver its callback, but it cannot spend this turn twice.
            if echoesKey, !drewThisInterval, !inLiveResize, window?.isKeyWindow == true {
                drawPendingPresentation()
            }
        } else {
            // A first commit can arrive before AppKit delivers its initial exposure notification.
            exposePresentation()
        }
    }

    /// Records a change to discardable editor presentation without asking the BEAM for a frame.
    package func invalidateLocalPresentation() {
        invalidatePresentation(recoverMissingObservation: true)
    }

    private func invalidatePresentation(recoverMissingObservation: Bool) {
        cancelPresentationObservation()
        canRecoverMissingObservation = recoverMissingObservation
        redrawRevision &+= 1
        retriedRefusal = false
        // A newer revision replaces the work, not the credit the renderer owes us.
        if case .waitingForCapacity = redrawDemand { return }
        redrawDemand = .requested
        if case .retry = redrawWakeup { cancelRedrawWakeup() }
        postDrawIfRequested()
    }

    /// Handoff frees native capacity, but only Core Animation can confirm visibility.
    /// If the final handoff goes unobserved, request one fresh exposure of the surface.
    private func watchForPresentationObservation(revision: UInt64) {
        guard revision == redrawRevision, revision != observedRedrawRevision,
              canRecoverMissingObservation, case .clean = redrawDemand else { return }
        let clock = presentationObservationClock
        presentationObservationTask = Task { @MainActor [weak self] in
            do { try await clock.sleep(for: .milliseconds(150)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.presentationObservationTask = nil
            guard self.presentationPreflightDiscardReason() == nil else { return }
            self.invalidatePresentation(recoverMissingObservation: false)
        }
    }

    private func cancelPresentationObservation() {
        presentationObservationTask?.cancel()
        presentationObservationTask = nil
    }

    private func postDrawIfRequested() {
        guard presentationAvailable, dispatcher.committedEditorSnapshot != nil,
              case .requested = redrawDemand, case .none = redrawWakeup else { return }
        redrawWakeup = .appKit
        needsDisplay = true
    }

    private func cancelRedrawWakeup() {
        if case .retry(let task) = redrawWakeup { task.cancel() }
        redrawWakeup = .none
    }

    private func armRedrawBoundary() {
        if redrawDisplayLink == nil, let window {
            let target = RedrawBoundaryTarget(view: self)
            let selector = #selector(RedrawBoundaryTarget.tick(_:))
            if let makeRedrawDisplayLink {
                redrawDisplayLink = makeRedrawDisplayLink(window, target, selector)
            } else {
#if DEBUG
                // NSWindow's link pauses when the window is covered; driven windows still present.
                if presentsWhileOccluded, let screen = window.screen {
                    redrawDisplayLink = screen.displayLink(target: target, selector: selector)
                } else {
                    redrawDisplayLink = window.displayLink(target: target, selector: selector)
                }
#else
                redrawDisplayLink = window.displayLink(target: target, selector: selector)
#endif
            }
            redrawDisplayLink?.add(to: .main, forMode: .common)
        }
        redrawDisplayLink?.isPaused = false
    }

    /// Returns the spent permission at the next display tick. AppKit still owns the draw.
    package func presentationBoundaryReached() {
        redrawDisplayLink?.isPaused = true
        guard presentationAvailable else { return }
        drewThisInterval = false
        if case .boundary = redrawWakeup {
            redrawWakeup = .none
            postDrawIfRequested()
        }
    }

    /// Discards every local interaction tied to the replaced BEAM and disables input.
    package func invalidateConnection() {
        self.encoder = ClosureOutboundActionEncoder { _ in .rejected(.disconnected) }
        inputEnabled = false
        handshakeEncoder = nil
        pendingKeyEcho = nil
        suspendPresentation(reason: .hidden)
        readySent = false
        pendingReadyEpoch = nil
        inputConnectionGeneration &+= 1
        horizontalPanSequence = 0
        pendingHorizontalPans.removeAll()
        verticalScrollSequence = 0
        pendingVerticalScrolls.removeAll()
        verticalScrollDirections.removeAll()
        textGestureWindows = [:]
        lastTextHover = nil
        invalidateAccessibilityConnection()
        consumeLeftGestureTail = consumeLeftGestureTail || leftMousePressActive || leftMouseDownPoint != nil || isDraggingScrollIndicator
        consumeRightGestureTail = consumeRightGestureTail || rightMousePressActive || controlClickIsSecondary
        consumeMiddleGestureTail = consumeMiddleGestureTail || middleMousePressActive
        leftMousePressActive = false
        rightMousePressActive = false
        middleMousePressActive = false
        cancelIMEComposition()
        lastMoveRow = -1
        lastMoveCol = -1
        lastPointerPoint = nil
        isMouseInGutter = false
        gutterHoverWindowId = nil
        gutterHoverRowIndex = nil
        setFoldCapsuleHover(nil)
        leftMouseDownPoint = nil
        leftMouseDragStarted = false
        thumbDragSession = nil
        scrollIndicatorTarget = nil
        isDraggingScrollIndicator = false
        scrollIndicatorDragOffset = nil
        hardResetSmoothScroll()
        foldTransition = nil
        foldWatchedContents = [:]
        _ = spaceLeader.cancel()
        lastCommandHeld = false
        clearOptimisticTextInputMode()
        cancelResizeFlushTask()
        resizeBookkeeping = LiveResizeBookkeeping()
        dividerDragState = .none
        setDividerCursorState(.none)
        setLinkCursorActive(false)
        resetInlineObjectInteraction()
    }

    /// Starts a handshake while keeping user input on the disconnected encoder.
    package func beginHandshake(with encoder: OutboundActionEncoding, keyHandoff: ProtocolEventHandoff?) {
        handshakeEncoder = encoder
        keyDeliveryHandoff = keyHandoff
        announceReadyIfLaidOut()
    }

    /// Enables input once the replacement has committed its first frame.
    package func installConnectionEncoder(_ encoder: OutboundActionEncoding) {
        handshakeEncoder = nil
        self.encoder = encoder
        focusPolicy.retireExtensionCardFocus()
        inputEnabled = true
        refreshPresentationAvailability()
    }

    /// Atomically replaces the input connection for callers that already own a valid encoder.
    package func replaceConnection(encoder: OutboundActionEncoding) {
        invalidateConnection()
        installConnectionEncoder(encoder)
    }

    /// Previous cursor position for accessibility change detection.
    var lastAccessibilityCursorRow: UInt16 = 0
    var lastAccessibilityCursorCol: UInt16 = 0

    /// AppKit may deliver an invalidation more than once, or before the next eligible interval.
    package override func draw(_ dirtyRect: NSRect) {
        drawPendingPresentation()
    }

    private func drawPendingPresentation() {
        guard case .appKit = redrawWakeup else { return }
        redrawWakeup = .none
        if let reason = presentationPreflightDiscardReason() {
            if presentationAvailable { suspendPresentation(reason: reason) }
            return
        }
        guard presentationAvailable, case .requested = redrawDemand,
              let committedSnapshot = dispatcher.committedEditorSnapshot else { return }
        guard !drewThisInterval else {
            redrawWakeup = .boundary
            armRedrawBoundary()
            return
        }

        // A single tick returns permission even if this draw drains the demand, so the next
        // isolated edit after idle doesn't have to wait an extra refresh. The link then parks.
        drewThisInterval = true
        armRedrawBoundary()
        redrawWakeup = .drawing
        redrawDemand = .clean
        defer {
            // Do not set needsDisplay inside AppKit's draw. It may clear the flag on return.
            if case .drawing = redrawWakeup {
                if case .requested = redrawDemand { redrawWakeup = .boundary }
                else { redrawWakeup = .none }
            }
        }
        let revision = redrawRevision
        let scale = Float(presentationScale ?? window?.backingScaleFactor ?? 2.0)
        reportAgentPromptFit(snapshot: committedSnapshot)
        reportPaneRowFits(snapshot: committedSnapshot)
        let promptPlacement = agentPromptPlacement

        let (localScrollPresentation, scrollAnimating) = prepareLocalScrollPresentationForDraw(committedSnapshot: committedSnapshot)
        let foldMotion = advanceFoldTransition(snapshot: committedSnapshot, localScroll: localScrollPresentation)
        if !isDraggingScrollIndicator {
            let metrics = committedSnapshot.activeSurface.flatMap {
                EditorScrollTrack.metrics(
                    surface: $0,
                    localTransform: localScrollPresentation,
                    rowPitch: cellHeight * CGFloat(committedSnapshot.frameState.lineSpacing)
                )
            }
            let top = metrics.flatMap { $0.canScroll ? $0.displayedTop : nil }
            if top != lastViewportTopForScroll {
                lastViewportTopForScroll = top
                if top != nil { flashScrollIndicator(requestDraw: false) }
            }
        }
        let validGutterHoverWindowId = gutterHoverWindowId.flatMap { windowId in
            committedSnapshot.windowIds.contains(windowId) ? windowId : nil
        }
        let validGutterHoverRowIndex = validGutterHoverWindowId == nil ? nil : gutterHoverRowIndex
        let validMouseInGutter = isMouseInGutter && validGutterHoverWindowId != nil
        let cursorAnimationGeneration = coreTextRenderer.cursorAnimationGeneration
        let presentationInputSeq = dispatcher.capturePresentationInputSeq()
        let connectionID = dispatcher.connectionID
        let presentationAvailabilityEpoch = presentationAvailabilityEpoch
        let textAttempt = dispatcher.textPresentationLeases.beginAttempt(committedSnapshot)
        let inlineObjectOpacity = inlineObjectOpacities(
            snapshot: committedSnapshot, composerShown: promptPlacement != nil, reduceMotion: !scrollAnimateEnabled)
        let submissionOutcome = coreTextRenderer.render(
            snapshot: committedSnapshot,
            fontManager: fontManager,
            cursorBlinkVisible: cursorBlinkVisible,
            isMouseInGutter: validMouseInGutter,
            gutterHoverWindowId: validGutterHoverWindowId,
            gutterHoverRowIndex: validGutterHoverRowIndex,
            drawableProvider: { [weak self] in
                guard let self else { return nil }
                if let drawableProvider = self.drawableProvider {
                    return drawableProvider()
                }
                // The renderer asks after its candidate completes, outside draw(), where MTKView.currentDrawable
                // returns the drawable it cached until the next draw(). Two attempts completing between draws
                // would then copy into and present one drawable, so each attempt takes its own from the layer.
                return (self.layer as? CAMetalLayer)?.nextDrawable()
            },
            viewportSize: drawableSize,
            contentScale: scale,
            scrollOffset: SIMD2<Float>(
                Float(localScrollPresentation?.offset.x ?? 0),
                Float(localScrollPresentation?.offset.y ?? 0)
            ),
            presentationWindowId: localScrollPresentation?.windowId,
            foldMotion: foldMotion,
            foldCapsuleHoverPoint: hoveredFoldCapsule.map { CGPoint(x: $0.midX, y: $0.midY) },
            inlineObjectHover: inlineObjectState.hover,
            inlineObjectOpacity: inlineObjectOpacity,
            promptPlacement: promptPlacement,
            markedText: markedEditorText,
            presentationInputSeq: presentationInputSeq,
            latencyRecorder: dispatcher.latency,
            connectionID: connectionID,
            isPresentationCurrent: { [weak self, weak dispatcher] in
                guard let self, let dispatcher else { return false }
                return dispatcher.isCurrentConnection(connectionID) &&
                    self.presentationAvailabilityEpoch == presentationAvailabilityEpoch &&
                    self.presentationAvailable && self.presentationPreflightDiscardReason() == nil
            },
            onPresentationFailed: { [weak self] in
                self?.presentationRefused(revision: revision)
            },
            onAttemptFinished: { [weak dispatcher] in
                guard let dispatcher, dispatcher.isCurrentConnection(connectionID) else { return }
                dispatcher.textPresentationLeases.finishAttempt(textAttempt)
            },
            onPresented: { [weak self] _ in
                self?.watchForPresentationObservation(revision: revision)
            },
            onInteractionPresented: { [weak self, localScrollPresentation] snapshot, textLayout, geometry in
                if let self, revision == self.redrawRevision {
                    self.observedRedrawRevision = revision
                    self.cancelPresentationObservation()
                }
                self?.promotePresentedSnapshot(
                    snapshot,
                    localScrollPresentation: localScrollPresentation,
                    geometry: geometry,
                    textLayout: textLayout,
                    connectionID: connectionID
                )
            }
        )
        switch submissionOutcome {
        case .submitted:
            dispatcher.acknowledgePresentationSubmission(inputSeq: presentationInputSeq)
            if coreTextRenderer.cursorAnimationGeneration != cursorAnimationGeneration { resetCursorBlink() }
            if scrollAnimating || coreTextRenderer.cursorAnimating || foldTransition != nil || inlineObjectState.fade.isAnimating {
                invalidateLocalPresentation()
            }
        case .deferredCapacity:
            cancelRedrawWakeup()
            redrawDemand = .waitingForCapacity(since: CACurrentMediaTime())
        case .failed:
            if case .clean = redrawDemand, case .drawing = redrawWakeup {
                redrawWakeup = .none
                presentationRefused(revision: revision)
            }
        }
        os_signpost(.event, log: renderLog, name: "DrawComplete")
    }

    private func presentationRefused(revision: UInt64) {
        guard revision == redrawRevision, case .clean = redrawDemand else { return }
        if retriedRefusal {
            // An isolated refusal heals on the next turn. A persistently unavailable surface
            // keeps its debt without ticking forever; fresh capacity, exposure or a change rearms it.
            redrawDemand = .parkedAfterFailure
        } else {
            retriedRefusal = true
            redrawDemand = .requested
            scheduleRedrawRetry()
        }
    }

    private func presentationCapacityAvailable() {
        switch redrawDemand {
        case .waitingForCapacity(let since):
            redrawDemand = .requested
            scheduleRedrawRetry(capacityWaitStartedAt: since)
        case .parkedAfterFailure:
            redrawDemand = .requested
            scheduleRedrawRetry()
        case .clean, .requested:
            break
        }
    }

    private func scheduleRedrawRetry(capacityWaitStartedAt: CFTimeInterval? = nil) {
        guard presentationAvailable, case .none = redrawWakeup else { return }
        let connectionID = dispatcher.connectionID
        redrawWakeup = .retry(Task { @MainActor [weak self] in
            await Task.yield()
            // Cancellation revokes wakeup ownership even if the continuation is already queued.
            guard !Task.isCancelled, let self else { return }
            self.redrawWakeup = .none
            guard self.dispatcher.isCurrentConnection(connectionID) else { return }
            if let since = capacityWaitStartedAt {
                os_signpost(.event, log: renderLog, name: "DeferredNativeRedraw",
                            "main_actor_wait_ms=%{public}.3f pending_redraw_count=1", (CACurrentMediaTime() - since) * 1_000)
            }
            self.postDrawIfRequested()
        })
    }

    private func invalidatePresentationGeometry() {
        presentationAvailabilityEpoch &+= 1
        invalidateLocalPresentation()
    }

    package var inFlightNativePresentationCountForTesting: Int { coreTextRenderer.inFlightPresentationCount }
    package var presentationObservationTaskForTesting: Task<Void, Never>? { presentationObservationTask }
    package var thumbDragWatchTaskForTesting: Task<Void, Never>? { thumbDragWatchTask }
    package var pendingRedrawRetryForTesting: Task<Void, Never>? {
        if case .retry(let task) = redrawWakeup { return task }
        return nil
    }

    private func promotePresentedSnapshot(
        _ snapshot: CommittedEditorSnapshot,
        localScrollPresentation: LocalScrollPresentation?,
        geometry: PresentedEditorGeometry,
        textLayout: PresentedTextLayout,
        connectionID: UInt64
    ) {
        guard dispatcher.isCurrentConnection(connectionID) else { return }
        dispatcher.promoteVisibleEditorPresentation(
            snapshot: snapshot,
            localTransform: localScrollPresentation,
            geometry: geometry,
            textLayout: textLayout,
            connectionID: connectionID
        )
        cancelIMECompositionIfTargetChanged()
        updateMingaCursorButtons(geometry.mingaCursors, snapshot: snapshot)
        publishAccessibilityPresentationChanges()
        // A capsule the presented frame no longer draws there (opened at once, edited away) is no longer hovered.
        if let hovered = hoveredFoldCapsule, !geometry.foldCapsules.contains(hovered) { setFoldCapsuleHover(nil) }
        reconcileInlineObjects(with: geometry)
        let epoch = presentationAvailabilityEpoch
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.presentationAvailabilityEpoch == epoch else { return }
            self.dispatcher.resolvePresentedOperation(
                snapshot: snapshot,
                focusReady: self.focusPolicy.presentationFocusReady(),
                connectionID: connectionID
            )
        }
        let cursor = snapshot.activeSurface.map { ($0.content.cursorRow, $0.content.cursorCol) } ?? (0, 0)
        if cursor.0 != lastAccessibilityCursorRow || cursor.1 != lastAccessibilityCursorCol {
            lastAccessibilityCursorRow = cursor.0
            lastAccessibilityCursorCol = cursor.1
            resetCursorBlink()
        }
    }

    /// Reconciles every local scroll transform against the exact committed snapshot rendered by
    /// this draw. Interaction remains bound to the last presented snapshot; only render-local
    /// prediction consumes committed-but-unpresented scroll acknowledgements.
    private func advanceFoldTransition(snapshot: CommittedEditorSnapshot, localScroll: LocalScrollPresentation?) -> FoldMotionFrame? {
        let now = CACurrentMediaTime()
        var active = runningFoldTransition(in: snapshot, at: now)
        var watched: [UInt16: CommittedWindow] = [:]
        for surface in snapshot.surfaces {
            guard surface.review == nil else { continue }
            let windowId = surface.windowId
            let content = surface.content
            if active == nil {
                active = startedFoldTransition(windowId: windowId, content: content, at: now, localScroll: localScroll)
            }
            watched[windowId] = content
        }
        foldWatchedContents = watched
        // A slide drops hover: the capsule under the pointer is moving or gone.
        if active != nil, foldTransition == nil { setFoldCapsuleHover(nil, requestDraw: false) }
        foldTransition = active
        guard let active else { return nil }
        return active.frame(at: now)
    }

    /// The transition in progress, or nil once its time is up or newer content arrived for its window.
    ///
    private func runningFoldTransition(in snapshot: CommittedEditorSnapshot, at now: CFTimeInterval) -> FoldTransition? {
        guard let transition = foldTransition else { return nil }
        if transition.isFinished(at: now) { return nil }
        let content = snapshot.content(for: transition.windowId)
        if !transition.continues(with: content) { return nil }
        return transition
    }

    /// A new transition for a window whose content changed since its last draw, when the change is one fold opening or closing.
    ///
    /// Compiled without optimization on purpose: the Swift 6.2.4 optimizer (CopyToBorrowOptimization) crashes on this function in optimized builds, here and when its body was inline in the caller. It runs once per window per draw, so the cost is nothing. Remove the attribute when CI's compiler no longer needs it.
    @_optimize(none)
    private func startedFoldTransition(
        windowId: UInt16, content: CommittedWindow, at now: CFTimeInterval, localScroll: LocalScrollPresentation?
    ) -> FoldTransition? {
        guard let previous = foldWatchedContents[windowId] else { return nil }
        if previous.renderIdentity == content.renderIdentity { return nil }
        let scrolling = localScroll?.windowId == windowId
        let dragging = isSelectionDragActive || thumbDragSession?.windowId == windowId
        return FoldTransition.begin(
            from: previous, to: content, at: now, localMotion: scrolling || dragging, reduceMotion: !scrollAnimateEnabled)
    }

    /// Ends a fold transition at its final state: the next draw shows the committed frame.
    func endFoldTransition() {
        guard foldTransition != nil else { return }
        foldTransition = nil
        invalidateLocalPresentation()
    }

    private func currentGridDimensions() -> GridDimensions {
        gridDimensions(width: frame.width, height: frame.height)
    }

    /// The editor grid this view reports for its current size and font (ADR-0001).
    /// The storyboard renderer checks it against the grid a transcript was laid out in.
    package var reportedGrid: (cols: UInt16, rows: UInt16, textInset: UInt8) {
        let grid = currentGridDimensions()
        return (grid.cols, grid.rows, grid.textInset)
    }

    /// The composer fit this view reports for its current placement and font, or nil when no composer is placed (ADR-0001).
    /// The storyboard renderer checks it against the fit a transcript was laid out in.
    package var reportedPromptFit: (cols: UInt16, rows: UInt16)? {
        guard let placement = agentPromptPlacement,
              let snapshot = dispatcher.committedEditorSnapshot,
              case let .agentPromptFit(_, _, columns, maxRows, _)? = placement.fit(
                  cellWidth: cellWidth, rowPitch: cellHeight * CGFloat(snapshot.frameState.lineSpacing), generation: 0)
        else { return nil }
        return (columns, maxRows)
    }

    private func gridDimensions(width: CGFloat, height: CGFloat, cellWidth: CGFloat? = nil, cellHeight: CGFloat? = nil) -> GridDimensions {
        let resolvedCellWidth = cellWidth ?? self.cellWidth
        let resolvedCellHeight = cellHeight ?? self.cellHeight
        guard resolvedCellWidth > 0, resolvedCellHeight > 0 else {
            return GridDimensions(cols: 1, rows: 1, textInset: 0)
        }

        // While the committed frame draws gutter margins, every pane draws them in points, so each pane
        // reports them as its own text inset rather than the grid reserving them once for the whole window.
        // A frame with no gutter chrome draws no margin and reports no inset.
        let cols = GridFit.colsThatFit(width: width, cellWidth: resolvedCellWidth)
        let rows = rowsThatFit(height: height, cellHeight: resolvedCellHeight, lineSpacing: dispatcher.frameState.lineSpacing)
        let textInset = dispatcher.drawsGutterMargins
            ? GridFit.textInsetColumns(insetPoints: CoreTextMetalRenderer.gutterPixelPaddingPt, cellWidth: resolvedCellWidth)
            : 0
        return GridDimensions(cols: cols, rows: rows, textInset: textInset)
    }

    /// The one and only row-fit floor (ADR-0001): content pixels divided by the
    /// spaced cell height, floored once, in the layer that owns the pixels. The
    /// BEAM consumes this verbatim and never re-derives a row count from spacing.
    /// Delegates to `GridFit.rowsThatFit` so the formula has one definition.
    private func rowsThatFit(height: CGFloat, cellHeight: CGFloat, lineSpacing: Float) -> UInt16 {
        GridFit.rowsThatFit(height: height, cellHeight: cellHeight, lineSpacing: lineSpacing)
    }

    // MARK: - Font update

    /// Called after FontManager applies a set_font command or display scale change.
    /// Resizes the grid from the manager-owned metrics and requests a fresh frame.
    package func fontConfigurationChanged(metricsChanged: Bool) {
        dispatcher.refreshConversationPaneGeometry()
        invalidatePresentationGeometry()
        guard metricsChanged else { return }

        let newCellW = fontManager.cellWidth
        let newCellH = CGFloat(fontManager.cellHeight)
        guard newCellW > 0, newCellH > 0 else { return }

        let grid = gridDimensions(width: frame.width, height: frame.height, cellWidth: newCellW, cellHeight: newCellH)

        if gridChanged(grid) {
            sendResize(grid)
        }
    }

    // MARK: - Window lifecycle

    package override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            cleanupWindowResources()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window = window else {
            cleanupWindowResources()
            return
        }

        // Correct the startup scale immediately when the window lands on a display different from NSScreen.main. The first setFrameSize call still owns the initial ready event.
        displayConfigurationChanged(newScale: window.backingScaleFactor, sendDimensions: false)

        // Restore window position and size from previous session.
        // This fires before the window is made key/visible, so the
        // saved frame is applied without a visible position jump.
        if savesFrameInApplicationPreferences {
            window.setFrameAutosaveName("MingaEditorWindow")
        }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)

        measureTitleBar(in: window)
        installWindowObserversIfNeeded(for: window)
        focusPolicy.attach(to: window)

        registerForDraggedTypes(Self.draggedFileTypes)

        window.acceptsMouseMovedEvents = true
        updateTrackingArea()
        observeScrollerStyle()
        observeAccessibilityChanges()
        refreshPresentationAvailability()
    }

    package override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let window else { return }
        displayConfigurationChanged(newScale: window.backingScaleFactor)
    }

    package override func viewDidHide() {
        super.viewDidHide()
        refreshPresentationAvailability()
    }

    package override func viewDidUnhide() {
        super.viewDidUnhide()
        refreshPresentationAvailability()
    }

    /// Applies a live display configuration update to the Metal surface.
    package func displayConfigurationChanged(newScale: CGFloat, forceResizeEvent: Bool = false, sendDimensions: Bool = true) {
        if presentationScale != newScale {
            presentationScale = newScale
            updateMetalBackingScale(newScale)
            invalidatePresentationGeometry()
        }
        let scaleChanged = abs(fontManager.scale - newScale) > 0.001

        if sendDimensions && (scaleChanged || forceResizeEvent) {
            sendCurrentGridSize(reason: "Display configuration changed")
        }

        if scaleChanged { onScaleFactorChanged?(newScale) }
    }

    /// Updates CAMetalLayer and drawable sizing to match the current display scale.
    private func updateMetalBackingScale(_ scale: CGFloat) {
        (layer as? CAMetalLayer)?.contentsScale = scale

        let pixelWidth = bounds.width * scale
        let pixelHeight = bounds.height * scale
        guard pixelWidth > 0, pixelHeight > 0 else { return }
        drawableSize = CGSize(width: pixelWidth, height: pixelHeight)
    }

    /// Sends ready once when a replacement connects after the window already has dimensions.
    package func announceReadyIfLaidOut() {
        guard !readySent else { return }
        sendCurrentGridSize(reason: "Window ready")
    }

    /// Re-announces `ready` tagged with the probe's `epoch` after the BEAM restarts over surviving pipes.
    package func respondToResetProbe(epoch: UInt32) {
        pendingKeyEcho = nil
        readySent = false
        pendingReadyEpoch = epoch
        horizontalPanSequence = 0
        pendingHorizontalPans.removeAll()
        lastTextHover = nil
        cancelRedrawWakeup()
        redrawDemand = .clean
        cancelResizeFlushTask()
        foldTransition = nil
        foldWatchedContents = [:]
        hardResetSmoothScroll()
        invalidatePresentationGeometry()
        sendCurrentGridSize(reason: "Reset probe \(epoch)")
    }

    /// Sends the current grid dimensions to the BEAM after an external display change.
    private func sendCurrentGridSize(reason: String) {
        guard frame.width > 0, frame.height > 0 else { return }
        guard inputEnabled || handshakeEncoder != nil else { return }

        let grid = currentGridDimensions()
        dispatcher.applyViewportResize(newCols: grid.cols, newRows: grid.rows)

        if readySent {
            reportedTextInset = grid.textInset
            gridEncoder.send(.resize(cols: grid.cols, rows: grid.rows, textInset: grid.textInset))
        } else {
            let connEpoch = pendingReadyEpoch
            pendingReadyEpoch = nil
            readySent = true
            reportedTextInset = grid.textInset
            gridEncoder.send(.ready(cols: grid.cols, rows: grid.rows, textInset: grid.textInset, connEpoch: connEpoch))
            sendForeground()
        }

        PortLogger.info("\(reason): \(grid.cols)x\(grid.rows) rows")
    }

    private func measureTitleBar(in window: NSWindow) {
        if let geometry = NativeTitleBarGeometry(window: window) {
            onTitleBarMeasured?(geometry)
        }
    }

    /// Registers for key-window notifications exactly once per window.
    private func installWindowObserversIfNeeded(for window: NSWindow) {
        guard observedWindow !== window else { return }

        removeWindowObservers()
        observedWindow = window

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResignKey),
            name: NSWindow.didResignKeyNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidEnterFullScreen),
            name: NSWindow.didEnterFullScreenNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidExitFullScreen),
            name: NSWindow.didExitFullScreenNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowPresentationAvailabilityDidChange),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowPresentationAvailabilityDidChange),
            name: NSWindow.didMiniaturizeNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowPresentationAvailabilityDidChange),
            name: NSWindow.didDeminiaturizeNotification,
            object: window
        )
#if DEBUG
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(drivenWindowDidChangeScreen),
            name: NSWindow.didChangeScreenNotification,
            object: window
        )
#endif
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationActiveStateDidChange),
            name: NSApplication.didBecomeActiveNotification,
            object: NSApp
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationActiveStateDidChange),
            name: NSApplication.didResignActiveNotification,
            object: NSApp
        )
        onFullScreenChanged?(window.styleMask.contains(.fullScreen))

    }

    /// Removes key-window notifications from the previously observed window.
    private func removeWindowObservers() {
        guard let observedWindow else { return }
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didBecomeKeyNotification,
            object: observedWindow
        )
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didResignKeyNotification,
            object: observedWindow
        )
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didEnterFullScreenNotification,
            object: observedWindow
        )
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didExitFullScreenNotification,
            object: observedWindow
        )
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didChangeOcclusionStateNotification,
            object: observedWindow
        )
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didMiniaturizeNotification,
            object: observedWindow
        )
        NotificationCenter.default.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: observedWindow)
#if DEBUG
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: observedWindow)
#endif
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: NSApp)
        onFullScreenChanged?(false)
        self.observedWindow = nil
    }

    /// Tells the BEAM whether the app is in the foreground. The BEAM learns it once after `ready` and on every change,
    /// and decides what follows (for example, whether a "needs you" turns into a notification).
    private func sendForeground() {
        gridEncoder.send(.frontendForeground(NSApp.isActive))
    }

    @objc private func applicationActiveStateDidChange(_ notification: Notification) {
        // Before `ready` the BEAM has no frontend to attach the fact to; `ready` is followed by the current state.
        guard readySent else { return }
        sendForeground()
    }

    /// Notifies the AppKit focus owner that SwiftUI updated the hosted editor view.
    package func swiftUIUpdateDidOccur() {
        focusPolicy.swiftUIUpdateDidOccur()
    }

#if DEBUG
    @objc private func drivenWindowDidChangeScreen(_ notification: Notification) {
        guard presentsWhileOccluded else { return }
        redrawDisplayLink?.invalidate()
        redrawDisplayLink = nil
        if presentationAvailable && drewThisInterval { armRedrawBoundary() }
    }
#endif

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        focusPolicy.windowDidBecomeKey()
        refreshAccessibilityNativeFocus()
        resetCursorBlink()
    }

    @objc private func windowDidEnterFullScreen(_ notification: Notification) {
        onFullScreenChanged?(true)
    }

    @objc private func windowDidExitFullScreen(_ notification: Notification) {
        onFullScreenChanged?(false)
        if let window { measureTitleBar(in: window) }
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
#if DEBUG
        if focusPolicy.activatesApplication { focusPolicy.windowDidResignKey() }
#else
        focusPolicy.windowDidResignKey()
#endif
        pendingKeyEcho = nil
        refreshAccessibilityNativeFocus()
        stopCursorBlink()
        applySpaceLeader(spaceLeader.cancel())
        // The window lost key while the thumb may still be held (system modal, Cmd-Tab, Mission
        // Control): no mouseUp is guaranteed, so discard the drag with its final target flushed
        // rather than leave the reconcile gate stuck open (Critical 1b / Critical 2, policy b).
        cancelThumbDragWithFlush()
    }

    @objc private func windowPresentationAvailabilityDidChange(_ notification: Notification) {
        refreshPresentationAvailability()
    }

    private func refreshPresentationAvailability() {
        if let reason = presentationPreflightDiscardReason() {
            if presentationAvailable { suspendPresentation(reason: reason) }
        } else if !presentationAvailable {
            exposePresentation()
        }
    }

    private func exposePresentation() {
        presentationAvailable = true
        // Suspension stops the fade without changing its last value. Don't carry
        // that frozen overlay opacity into a fresh exposure.
        if !alwaysShowScrollbar, scrollFadeTask == nil { coreTextRenderer.scrollIndicatorAlpha = 0 }
        invalidateLocalPresentation()
        resetCursorBlink()
        armThumbDragWatch()
    }

    private func suspendPresentation(reason: LatencyRecorder.DiscardReason) {
        presentationAvailable = false
        presentationAvailabilityEpoch &+= 1
        cancelRedrawWakeup()
        cancelPresentationObservation()
        cancelThumbDragWatch()
        redrawDisplayLink?.invalidate()
        redrawDisplayLink = nil
        redrawDemand = .requested
        stopCursorBlink()
        scrollFadeTask?.cancel()
        scrollFadeTask = nil
        discardPresentationSample(reason)
    }

    private func discardPresentationSample(_ reason: LatencyRecorder.DiscardReason) {
        if reason == .occluded { dispatcher.deferOccludedPresentation() }
        else { dispatcher.discardPendingPresentation(reason: reason) }
    }

    private func presentationPreflightDiscardReason() -> LatencyRecorder.DiscardReason? {
        let hidden = !inputEnabled || window == nil || isHiddenOrHasHiddenAncestor ||
            window?.isVisible == false || window?.isMiniaturized == true
        var occluded = window.map { !$0.occlusionState.contains(.visible) } ?? false
#if DEBUG
        // A driven instance (#4656) draws while other windows cover it, so a capture never waits on the screen.
        if presentsWhileOccluded { occluded = false }
#endif
        return PresentationSamplePreflight.discardReason(
            screenAsleep: isScreenAsleep, hidden: hidden, occluded: occluded
        )
    }

    package override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            refreshAccessibilityNativeFocus()
            resetCursorBlink()
        }
        return result
    }

    package override func resignFirstResponder() -> Bool {
        cancelIMEComposition()
        let result = super.resignFirstResponder()
        if result {
            applySpaceLeader(spaceLeader.cancel())
            clearAccessibilityNativeFocus()
            stopCursorBlink()
        }
        return result
    }

    package override func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = frame.size != newSize
        super.setFrameSize(newSize)
        if sizeChanged {
            endFoldTransition()
            // Draw the last committed layout cropped to the new drawable even if
            // the grid dimensions did not change or the BEAM has not echoed yet.
            invalidatePresentationGeometry()
        }

        guard inputEnabled || handshakeEncoder != nil, newSize.width > 0, newSize.height > 0 else { return }

        let grid = gridDimensions(width: newSize.width, height: newSize.height)

        if !readySent {
            // First real frame size: send the ready event with actual
            // window dimensions so the BEAM never sees wrong defaults.
            let connEpoch = pendingReadyEpoch
            pendingReadyEpoch = nil
            readySent = true
            dispatcher.applyViewportResize(newCols: grid.cols, newRows: grid.rows)
            reportedTextInset = grid.textInset
            gridEncoder.send(.ready(cols: grid.cols, rows: grid.rows, textInset: grid.textInset, connEpoch: connEpoch))
            sendForeground()
            os_signpost(.event, log: startupLog, name: "ReadySent", "%{public}dx%{public}d", grid.cols, grid.rows)
            PortLogger.info("Window ready: \(grid.cols)x\(grid.rows) rows (\(Int(newSize.width))x\(Int(newSize.height))pt)")
        } else if inLiveResize {
            // Window-edge drag in progress: present the last committed frame cropped
            // top-left and defer the BEAM re-layout to the trailing edge (#2655). We do
            // NOT applyViewportResize here so frameState keeps the committed grid, which
            // is what the crop displays and what pointer hit-testing must agree with.
            handleLiveResize(to: grid)
        } else if gridChanged(grid) {
            sendResize(grid)
            PortLogger.debug("Window resized: \(grid.cols)x\(grid.rows) rows")
        }
    }

    // MARK: - Live resize

    /// AppKit is about to drive a run of `setFrameSize` calls from a window-edge drag.
    /// A resize is an authoritative layout change, so discard any in-flight presentation
    /// scroll animation (settle, rubber-band) and scroll-thumb drag state: they were
    /// computed against the old geometry and must not fight the resize.
    package override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        // The crop presented during the drag relies on the drawable auto-tracking the
        // view (see handleLiveResize); catch a future autoResizeDrawable flip loudly
        // instead of silently sample-stretching every resize.
        assert(autoResizeDrawable, "live-resize crop requires MTKView.autoResizeDrawable")
        resetSmoothScrollState()
        // resetSmoothScrollState deliberately spares a live thumb drag; a window
        // resize invalidates the drag's geometry, so it is a forced-reset path:
        // flush the final target (position is never silently dropped), then clear.
        cancelThumbDragWithFlush()
        isDraggingScrollIndicator = false
        scrollIndicatorTarget = nil
        scrollIndicatorDragOffset = nil
        // Pointer input is dropped during the resize (AC5), so a mouseUp that would
        // end an in-flight press may never reach the BEAM. Mirror the thumb-drag
        // rule: complete the gesture (send the release) before clearing its state.
        if leftMouseDownPoint != nil {
            let point = leftMouseDownPoint ?? .zero
            let (row, col) = rawCellPosition(at: point)
            if !sendPresentedText(at: point, button: MOUSE_BUTTON_LEFT, modifiers: 0, eventType: MOUSE_RELEASE, clickCount: 1) {
                encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_LEFT, modifiers: 0, eventType: MOUSE_RELEASE, clickCount: 1))
            }
        }
        leftMouseDownPoint = nil
        leftMouseDragStarted = false
        if dividerDragState != .none {
            dividerDragState = .none
            setDividerCursorState(.none)
        }
    }

    /// The drag ended. Flush any deferred resize immediately so the view snaps once to a
    /// fresh committed layout at the final size (AC2) instead of waiting for the trailing timer.
    package override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        flushPendingResize()
    }

    /// Observes one live-resize frame through the pure bookkeeping state machine and runs the
    /// resulting side effect: flush now (max-wait cap), (re)schedule the trailing flush, or
    /// cancel a pending flush when the drag returns to the committed size.
    private func handleLiveResize(to grid: GridDimensions) {
        let live = LiveResizeBookkeeping.Grid(cols: grid.cols, rows: grid.rows)
        let committed = LiveResizeBookkeeping.Grid(cols: dispatcher.frameState.cols, rows: dispatcher.frameState.rows)
        let now = CACurrentMediaTime()

        switch resizeBookkeeping.onFrame(live: live, committed: committed, now: now, config: Self.resizeDebounceConfig) {
        case .flushNow(let target):
            cancelResizeFlushTask()
            sendLiveResize(cols: target.cols, rows: target.rows)
        case .schedule(let deadline):
            scheduleResizeFlush(at: deadline, now: now)
        case .cancelPending:
            // The drag came back to the committed grid: drop the timer so no stale resize fires.
            cancelResizeFlushTask()
        case .noop:
            break
        }
    }

    /// Schedules a single trailing flush at an absolute `CACurrentMediaTime` deadline,
    /// replacing any previously scheduled one. Structured concurrency keeps the flush closure
    /// provably main-actor isolated and cheaply cancelable.
    private func scheduleResizeFlush(at deadline: TimeInterval, now: TimeInterval) {
        resizeDebounceTask?.cancel()
        let delay = max(deadline - now, 0)
        resizeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.flushPendingResize()
        }
    }

    /// Cancels the trailing flush task, if any.
    private func cancelResizeFlushTask() {
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
    }

    /// Flushes any deferred resize to the BEAM (one committed re-layout) and clears the
    /// debounce bookkeeping. Idempotent: a no-op when nothing is pending or the pending grid
    /// already matches the committed frame (the drag-away-and-back guard, re-applied here).
    /// Internal so integration tests can pin the exactly-once/idempotent contract.
    package func flushPendingResize() {
        cancelResizeFlushTask()
        let committed = LiveResizeBookkeeping.Grid(cols: dispatcher.frameState.cols, rows: dispatcher.frameState.rows)
        guard let target = resizeBookkeeping.takeFlush(committed: committed) else { return }
        sendLiveResize(cols: target.cols, rows: target.rows)
    }

    /// Commits a debounced live-resize grid: updates local frame metadata and notifies the BEAM.
    private func sendLiveResize(cols: UInt16, rows: UInt16) {
        dispatcher.applyViewportResize(newCols: cols, newRows: rows)
        gridEncoder.send(.resize(cols: cols, rows: rows, textInset: reportedTextInset))
        PortLogger.debug("Window resized (debounced): \(cols)x\(rows) rows")
    }

    // MARK: - Scroll indicator interaction

    /// Whether the user is currently dragging the scroll indicator.
    var isDraggingScrollIndicator = false

    /// Pointer offset from the rendered thumb's top edge captured at drag start.
    var scrollIndicatorDragOffset: CGFloat?

    // MARK: - Line spacing

    /// Called when the BEAM sends a new line_spacing value (opcode 0x92). By the
    /// time this fires the dispatcher has already stored the new spacing, so we
    /// recompute rows-that-fit once against the spaced cell height (ADR-0001) and,
    /// if it changed, send an ordinary resize. The BEAM re-lays-out in the given
    /// rows without any spacing math of its own. A resize never re-triggers 0x92
    /// (the emit is fingerprint-gated on the spacing value), so there is no loop.
    package func lineSpacingChanged(_ spacing: Float) {
        guard frame.width > 0, frame.height > 0 else { return }
        let grid = currentGridDimensions()

        if gridChanged(grid) {
            sendResize(grid)
        }
    }

    /// Called when the committed frame starts or stops drawing gutter margins. The text inset follows them,
    /// so the BEAM gets an ordinary resize with the new inset; the grid itself is unchanged.
    package func gutterMarginsChanged() {
        guard frame.width > 0, frame.height > 0, readySent else { return }
        let grid = currentGridDimensions()
        if gridChanged(grid) {
            sendResize(grid)
        }
    }

    /// Whether the grid or its text inset differs from what the BEAM last laid out in.
    private func gridChanged(_ grid: GridDimensions) -> Bool {
        grid.cols != dispatcher.frameState.cols || grid.rows != dispatcher.frameState.rows
            || grid.textInset != reportedTextInset
    }

    /// Commits a new grid locally and reports it, with its text inset, to the BEAM.
    private func sendResize(_ grid: GridDimensions) {
        dispatcher.applyViewportResize(newCols: grid.cols, newRows: grid.rows)
        reportedTextInset = grid.textInset
        gridEncoder.send(.resize(cols: grid.cols, rows: grid.rows, textInset: grid.textInset))
    }

    // MARK: - Tracking area

    private func updateTrackingArea() {
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Agent chat key forwarding

    /// Publishes overlay presence to the sole responder policy.
    package func setAgentChatVisible(_ visible: Bool) {
        guard agentChatVisible != visible else { return }
        focusPolicy.agentOverlayVisibilityDidChange(visible)
        layer?.isOpaque = !visible
        if !visible {
            inlineObjectState.pendingVimDropFocus = false
            agentPromptPlacement = nil
            agentPromptPlacementOwner = nil
            lastPromptFit = nil
            lastPaneRowFits.removeAll(keepingCapacity: true)
            promptScrollAccumulator.reset()
        }
        invalidatePresentationGeometry()
    }

    /// Scroll accumulator for smooth trackpad scrolling. Extracted into a
    /// pure struct so the accumulation math is unit-testable.
    var scrollAccumulator = ScrollAccumulator()

    // MARK: - Scroll indicator fade

    /// Pending scroll indicator fade animation.
    var scrollFadeTask: Task<Void, Never>?

    /// Clock for the scroll indicator idle delay and fade steps. Tests inject a manual clock.
    package var scrollFadeClock: any Clock<Duration> = ContinuousClock()

    /// The current fade animation, so tests can wait for a cancelled fade to finish.
    package var scrollFadeTaskForTesting: Task<Void, Never>? { scrollFadeTask }

    /// Whether the system prefers always-visible scrollers.
    var alwaysShowScrollbar: Bool = false

#if DEBUG
    /// Set by the debug control socket (#4656): draw and present while other windows cover this one.
    package var presentsWhileOccluded = false

    /// The row height the editor scrolls by: the cell height times the committed line spacing.
    var scrollRowHeightForDriver: CGFloat { effectiveCellHeight }

    /// The split dividers of the frame on screen, each as the band (view points) a press inside starts a divider drag from, as `dividerHitState` tests it (#4742).
    package var dividerFramesForDriver: [(frame: CGRect, vertical: Bool)] {
        guard let snapshot = editorPresentationSnapshot else { return [] }
        let tolerance = dividerHitHalfTolerance
        var dividers: [(frame: CGRect, vertical: Bool)] = []
        func add(_ frame: CGRect, vertical: Bool) {
            guard !dividers.contains(where: { $0.frame == frame }) else { return }
            dividers.append((frame, vertical))
        }
        for region in snapshot.surfaces.flatMap(\.paneGeometry.hitRegions) where region.kind == .divider {
            let rect = region.rect
            if rect.height > rect.width {
                add(CGRect(x: CGFloat(rect.col) * cellWidth - tolerance, y: CGFloat(rect.row) * effectiveCellHeight,
                           width: tolerance * 2, height: CGFloat(rect.height) * effectiveCellHeight), vertical: true)
            } else {
                add(CGRect(x: CGFloat(rect.col) * cellWidth,
                           y: (CGFloat(rect.row) + 0.5) * effectiveCellHeight - tolerance,
                           width: CGFloat(rect.width) * cellWidth, height: tolerance * 2), vertical: false)
            }
        }
        guard dividers.isEmpty else { return dividers }
        // A frame without divider hit regions still draws its separators, and a press on one starts a drag.
        for separator in snapshot.metadata.verticalSeparators {
            add(CGRect(x: CGFloat(separator.col) * cellWidth - tolerance, y: CGFloat(separator.startRow) * effectiveCellHeight,
                       width: tolerance * 2,
                       height: CGFloat(Int(separator.endRow) - Int(separator.startRow) + 1) * effectiveCellHeight), vertical: true)
        }
        for separator in snapshot.metadata.horizontalSeparators {
            add(CGRect(x: CGFloat(separator.col) * cellWidth,
                       y: (CGFloat(separator.row) + 0.5) * effectiveCellHeight - tolerance,
                       width: CGFloat(separator.width) * cellWidth, height: tolerance * 2), vertical: false)
        }
        return dividers
    }

    /// True while a discrete tick, elastic spring, horizontal settle or fold transition moves rows.
    var presentationIsAnimatingForDriver: Bool {
        scrollSettleAnimator.isActive || scrollElasticAnimator.isActive || scrollHorizontalAnimator.isActive
            || foldTransition != nil
    }

    /// Sends an input barrier after the input already sent and returns its sequence, or nil when the BEAM is not connected. The sequence comes from the key-press counter, so frames order it with key input; it is not a keystroke, so it records no latency sample.
    func sendInputBarrierForDriver() -> UInt32? {
        let sequence = dispatcher.latency.stamp()
        dispatcher.latency.discard(seq: sequence, reason: .superseded)
        return encoder.send(.inputBarrier(sequence: sequence)).wasAccepted ? sequence : nil
    }

    package struct InteractionSnapshot {
        package let hasMarkedText: Bool
        package let markedRange: NSRange
        package let hoverRow: Int16
        package let hoverCol: Int16
        package let selectionDragActive: Bool
        package let selectionDragStarted: Bool
        package let scrollWindowId: UInt16?
        package let scrollOffset: CGPoint
        package let inputConnectionGeneration: UInt64
        package let consumesLeftGestureTail: Bool
        package let consumesRightGestureTail: Bool
        package let consumesMiddleGestureTail: Bool
        package let inputEnabled: Bool
    }

    /// Read-only test seam for native interaction ownership across SwiftUI publication.
    package var interactionSnapshot: InteractionSnapshot {
        InteractionSnapshot(
            hasMarkedText: imeComposition.hasMarkedText,
            markedRange: imeComposition.markedRange,
            hoverRow: lastMoveRow,
            hoverCol: lastMoveCol,
            selectionDragActive: isSelectionDragActive,
            selectionDragStarted: leftMouseDragStarted,
            scrollWindowId: localScrollPresentation?.windowId,
            scrollOffset: localScrollPresentation?.offset ?? .zero,
            inputConnectionGeneration: inputConnectionGeneration,
            consumesLeftGestureTail: consumeLeftGestureTail,
            consumesRightGestureTail: consumeRightGestureTail,
            consumesMiddleGestureTail: consumeMiddleGestureTail,
            inputEnabled: inputEnabled
        )
    }

#endif

    // MARK: - Pinch-to-zoom (magnification gesture)

    /// Accumulated magnification delta since the gesture began.
    var magnifyAccumulator: CGFloat = 0

    /// Threshold for one font size step. ~0.1 matches a natural pinch increment.
    let magnifyStepThreshold: CGFloat = 0.1

    /// Font size adjust direction constants matching the protocol.
    let fontSizeDecrease: UInt8 = 0x00
    let fontSizeIncrease: UInt8 = 0x01
    let fontSizeReset: UInt8 = 0x02

    // MARK: - Helpers

    var effectiveCellHeight: CGFloat {
        let lineSpacing = editorPresentationSnapshot?.frameState.lineSpacing ?? dispatcher.committedEditorSnapshot?.frameState.lineSpacing ?? dispatcher.frameState.lineSpacing
        return cellHeight * CGFloat(lineSpacing)
    }

}
