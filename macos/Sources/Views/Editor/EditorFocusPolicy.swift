import AppKit
import Combine
import MingaProtocol
@_spi(FocusPolicy) import MingaUI
import os

private let focusLogger = Logger(subsystem: PortLogger.subsystem, category: "Focus")

/// Owns AppKit focus reclamation and window input observation for one editor view.
@MainActor
package final class EditorFocusPolicy: EditorFocusControlling {
    private static let maximumLoggedFirstResponderEvents = 32

    private weak var editorView: NSView?
    private weak var attachedWindow: NSWindow?
#if DEBUG
    /// Cleared for an instance the debug control socket drives (#4656): it never activates itself or takes the key window, so the user keeps the keyboard.
    package var activatesApplication = true
#endif
    private let focusDiagnosticLog = EditorFocusDiagnosticLog()
    private var firstResponderTask: Task<Void, Never>?
    private var extensionCardFocusObservation: AnyCancellable?
    private var windowUpdateTask: Task<Void, Never>?
    private var applicationActivationTask: Task<Void, Never>?
    private var deferredReclaimTask: Task<Void, Never>?
    private var windowEventMonitor: Any?
    private var nativeModalDepth = 0
    private var leftMouseDownActive = false
    private var nativeSelectionSurface: UInt8?
    private var presentationFocusRequested = false
    private var firstResponderEventCount = 0
    package let focusOwnerState: FocusOwnerState
    package private(set) var decodedOwner: Wire.FocusOwner?
    package private(set) var pendingOwnerApply = false
    private weak var pickerQuery: NSResponder?
    private weak var searchQuery: NSResponder?
    private weak var inlineEdit: NSResponder?
    private weak var localTextField: NSResponder?
    private var localTextFieldWantsFocus = false
    private var modalKeyHandlerID: UUID?
    private var modalKeyHandler: (@MainActor (NSEvent) -> Bool)?
    private weak var sidebarPanel: (any NativePanelFocusResponder)?
    private weak var trailingSidebarPanel: (any NativePanelFocusResponder)?
    private weak var editTimelinePanel: (any NativePanelFocusResponder)?
    private var extensionPanels: [UInt64: WeakPanelResponder] = [:]
    private weak var agentChatPanel: (any NativePanelFocusResponder)?
    private weak var agentWorkingFolderPanel: (any NativePanelFocusResponder)?
    private weak var subagentPeekPanel: (any NativePanelFocusResponder)?
    private weak var agentErrorRecoveryPanel: (any NativePanelFocusResponder)?
    private var activeNativePanel: NativePanelFocusKind?

    private struct MarkedRail {
        let kind: NativePanelFocusKind
        let offer: UInt64
    }

    private enum SidebarFocusMark {
        case stockSessions
        case extensionRail(MarkedRail)
    }

    private var committedMarkedRail: SidebarFocusMark?
    private var pendingMarkedRail: MarkedRail?

    private enum ExtensionFocus: Equatable {
        case card(UInt64)
        case rail(UInt64)

        var offer: UInt64 {
            switch self { case .card(let offer), .rail(let offer): offer }
        }

        func verb(entered: Bool) -> String {
            switch self {
            case .card: entered ? "enter" : "leave"
            case .rail: entered ? "rail_enter" : "rail_leave"
            }
        }
    }

    private weak var observedExtensionResponder: (any NativePanelFocusResponder)?
    private var observedExtensionFocus: ExtensionFocus?
    private var reportedExtensionFocus: ExtensionFocus?
    private var pendingExtensionEscape: UInt32?
    private var windowResignedKey = false
    private var applyingOwner = false

    private struct WeakPanelResponder {
        weak var responder: (any NativePanelFocusResponder)?
    }

    package private(set) var agentOverlayVisible = false
    /// Counts deferred reclaims ever scheduled, so a waiter can tell whether new reclaim work arrived while it was settling.
    package private(set) var deferredReclaimsScheduled = 0

    package convenience init(editorView: EditorNSView) {
        self.init(editorView: editorView, focusOwnerState: editorView.dispatcher.guiState.focusOwnerState)
    }

    /// Accepts a real NSView so offscreen-window tests exercise the AppKit responder chain.
    package init(editorView: NSView, focusOwnerState: FocusOwnerState) {
        self.editorView = editorView
        self.focusOwnerState = focusOwnerState
    }

    /// Records the authoritative owner only after its frame commits.
    package func focusOwnerDidChange(_ owner: Wire.FocusOwner) {
        let changed = publishFocusOwner(owner)
        reconcileFocusOwner(owner, changed: changed)
    }

    /// Installs input-visible facts without asking AppKit to change its responder.
    package func publishFocusOwner(_ owner: Wire.FocusOwner) -> Bool {
        let ownerChanged = decodedOwner != owner && (decodedOwner != nil || owner.ownsActMenu)
        decodedOwner = owner
        if owner.responderKind != .editorView {
            localTextFieldWantsFocus = false
        }
        focusOwnerState.publish(owner: owner)
        return ownerChanged
    }

    /// The mark is a presentation request on transition, not a standing instruction
    /// to undo local focus changes. Sample the whole retained composition after ACK.
    package func reconcileCommittedFocus(ownerChanged: Bool?) {
        let markedRail = committedOwnerAllowsPanelFocus ? committedRailFocusMark() : nil
        let markChanged = switch (committedMarkedRail, markedRail) {
        case (.stockSessions, .stockSessions), (nil, nil): false
        case (.extensionRail(let old), .extensionRail(let new)): old.kind != new.kind || old.offer != new.offer
        default: true
        }
        if markChanged {
            committedMarkedRail = markedRail
            pendingMarkedRail = nil
            if case .extensionRail(let target) = markedRail, nativeModalDepth == 0, modalKeyHandlerID == nil {
                pendingMarkedRail = target
            } else if case .stockSessions = markedRail {
                // Stock Sessions uses the editor responder and its own BEAM keymap.
                clearActiveNativePanel()
            }
        }
        if let ownerChanged, let owner = decodedOwner {
            reconcileFocusOwner(owner, changed: ownerChanged)
        } else if markChanged {
            applyDecodedOwner()
            syncExtensionCardFocus()
        }
    }

    private func committedRailFocusMark() -> SidebarFocusMark? {
        guard let editor = editorView as? EditorNSView else { return nil }
        for state in editor.dispatcher.guiState.extensionSidebarsState.orderedStates {
            let list = state.list
            guard list.focused else { continue }
            if StructuredListKeyboardResponder.isStockSessions(list) { return .stockSessions }
            if let offer = StructuredListKeyboardResponder.extensionRailOffer(for: list),
               let kind = StructuredListView.sidebarFocusKind(for: list.placement) {
                return .extensionRail(MarkedRail(kind: kind, offer: offer))
            }
        }
        return nil
    }

    private func reconcileFocusOwner(_ owner: Wire.FocusOwner, changed ownerChanged: Bool) {
        if owner.ownsBlockingOverlay || (ownerChanged && focusedExtensionPanel == nil) {
            clearActiveNativePanel()
        }
        if ownerChanged {
            (editorView as? EditorNSView)?.keyboardOwnerDidChange()
        }
        applyDecodedOwner()
        syncExtensionCardFocus()
    }

    /// Registers a field even when SwiftUI has not attached it to its window yet.
    package func register(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder) {
        switch kind {
        case .editorView: return
        case .pickerQuery: pickerQuery = responder
        case .searchQuery: searchQuery = responder
        case .inlineEdit: inlineEdit = responder
        }
        applyDecodedOwner()
        scheduleDeferredReclaim()
    }

    /// The native hierarchy may attach a field after registration's deferred
    /// reclaim has already run. Retry causally on that real lifecycle event.
    package func nativeResponderDidAttach(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder) {
        guard self.responder(for: kind) === responder,
              let window = attachedWindow,
              (responder as? NSView)?.window === window else { return }
        applyDecodedOwner()
        scheduleDeferredReclaim()
    }

    /// Removes only this instance; dismantling an old hierarchy cannot unregister its replacement.
    package func unregister(_ responder: NSResponder, as kind: Wire.FocusOwner.Responder) {
        guard self.responder(for: kind) === responder else { return }
        unregister(kind: kind)
    }

    /// Registers a surface-local native text field (such as onboarding's custom font input)
    /// without replacing any committed `Wire.FocusOwner.Responder` registration.
    package func registerLocalTextField(_ responder: NSResponder, wantsFocus: Bool) {
        if wantsFocus {
            pendingMarkedRail = nil
            if activeNativePanel != nil {
                clearActiveNativePanel()
            }
            localTextField = responder
            localTextFieldWantsFocus = true
            applyDecodedOwner()
            scheduleDeferredReclaim()
        } else if localTextField === responder {
            localTextFieldWantsFocus = false
            applyDecodedOwner()
        }
    }

    /// Retries focus once a registered local native text field attaches to its window.
    package func nativeLocalTextFieldDidAttach(_ responder: NSResponder) {
        guard localTextField === responder,
              localTextFieldWantsFocus,
              let window = attachedWindow,
              (responder as? NSView)?.window === window else { return }
        applyDecodedOwner()
        scheduleDeferredReclaim()
    }

    /// Unregisters only this exact local text field instance; dismantling an old field cannot clear its replacement.
    package func unregisterLocalTextField(_ responder: NSResponder) {
        guard localTextField === responder else { return }
        localTextField = nil
        localTextFieldWantsFocus = false
        if nativeModalDepth == 0, let window = attachedWindow, hasFocus(responder, in: window) {
            window.endEditing(for: responder)
        }
        applyDecodedOwner()
    }

    func unregister(kind: Wire.FocusOwner.Responder) {
        switch kind {
        case .editorView: return
        case .pickerQuery: pickerQuery = nil
        case .searchQuery: searchQuery = nil
        case .inlineEdit: inlineEdit = nil
        }
        applyDecodedOwner()
    }

    package func registerNativePanel(_ responder: any NativePanelFocusResponder, kind: NativePanelFocusKind) {
        switch kind {
        case .sidebar:
            sidebarPanel = responder
            if attachedWindow?.firstResponder === responder { syncExtensionCardFocus() }
        case .trailingSidebar:
            trailingSidebarPanel = responder
            if attachedWindow?.firstResponder === responder { syncExtensionCardFocus() }
        case .editTimeline: editTimelinePanel = responder
        case .extensionPanel(let cardID):
            extensionPanels[cardID] = WeakPanelResponder(responder: responder)
            if attachedWindow?.firstResponder === responder { syncExtensionCardFocus() }
        case .agentChat: agentChatPanel = responder
        case .agentWorkingFolder: agentWorkingFolderPanel = responder
        case .subagentPeek: subagentPeekPanel = responder
        case .agentErrorRecovery: agentErrorRecoveryPanel = responder
        }
        if let pendingMarkedRail, pendingMarkedRail.kind == kind,
           responder.extensionRailFocusOffer == pendingMarkedRail.offer,
           let window = attachedWindow, (responder as? NSView)?.window === window {
            scheduleDeferredReclaim()
        }
    }

    package func unregisterNativePanel(_ responder: any NativePanelFocusResponder, kind: NativePanelFocusKind) {
        switch kind {
        case .sidebar:
            guard sidebarPanel === responder else { return }
            sidebarPanel = nil
        case .trailingSidebar:
            guard trailingSidebarPanel === responder else { return }
            trailingSidebarPanel = nil
        case .editTimeline:
            guard editTimelinePanel === responder else { return }
            editTimelinePanel = nil
        case .extensionPanel(let cardID):
            guard extensionPanels[cardID]?.responder === responder else { return }
            extensionPanels.removeValue(forKey: cardID)
        case .agentChat:
            guard agentChatPanel === responder else { return }
            agentChatPanel = nil
        case .agentWorkingFolder:
            guard agentWorkingFolderPanel === responder else { return }
            agentWorkingFolderPanel = nil
        case .subagentPeek:
            guard subagentPeekPanel === responder else { return }
            subagentPeekPanel = nil
        case .agentErrorRecovery:
            guard agentErrorRecoveryPanel === responder else { return }
            agentErrorRecoveryPanel = nil
        }
        if activeNativePanel == kind {
            activeNativePanel = nil
            responder.exitPanelFocus()
            applyDecodedOwner()
        }
        syncExtensionCardFocus()
    }

    private var focusedExtensionPanel: (any NativePanelFocusResponder)? {
        guard let firstResponder = attachedWindow?.firstResponder else { return nil }
        if let sidebarPanel, firstResponder === sidebarPanel, sidebarPanel.extensionRailFocusOffer != nil {
            return sidebarPanel
        }
        if let trailingSidebarPanel, firstResponder === trailingSidebarPanel, trailingSidebarPanel.extensionRailFocusOffer != nil {
            return trailingSidebarPanel
        }
        return extensionPanels.values.lazy.compactMap(\.responder).first { $0 === firstResponder }
    }

    /// Sample the current responder, never the responder that triggered a teardown.
    private func syncExtensionCardFocus() {
        let responder = nativeModalDepth == 0 && modalKeyHandlerID == nil && !windowResignedKey
            && committedOwnerAllowsPanelFocus ? focusedExtensionPanel : nil
        let focus = responder?.extensionRailFocusOffer.map(ExtensionFocus.rail)
            ?? responder?.extensionCardFocusOffer.map(ExtensionFocus.card)
        if observedExtensionResponder !== responder || observedExtensionFocus != focus {
            pendingExtensionEscape = nil
            // A replacement responder can mount on the same committed offer.
            if let focus, focus == reportedExtensionFocus, let editorView = editorView as? EditorNSView {
                let leave = OutboundAction.surfaceAction(surface: .singleton(.extensionCardFocus),
                    offer: focus.offer, actionID: focus.verb(entered: false), rowID: 0)
                if editorView.encoder.send(leave).wasAccepted { reportedExtensionFocus = nil }
            }
            observedExtensionResponder = responder
            observedExtensionFocus = focus
        }
        guard focus != reportedExtensionFocus, let changed = focus ?? reportedExtensionFocus,
              let editorView = editorView as? EditorNSView else { return }
        let action = OutboundAction.surfaceAction(surface: .singleton(.extensionCardFocus),
            offer: changed.offer, actionID: changed.verb(entered: focus != nil), rowID: 0)
        if editorView.encoder.send(action).wasAccepted { reportedExtensionFocus = focus }
    }

    package func retireExtensionCardFocus() {
        committedMarkedRail = nil
        pendingMarkedRail = nil
        reportedExtensionFocus = nil
        observedExtensionFocus = nil
        observedExtensionResponder = nil
        pendingExtensionEscape = nil
    }

    package var extensionCardHasNativeFocus: Bool { focusedExtensionPanel != nil }

    package func routeExtensionCardKey(_ event: NSEvent, from responder: any NativePanelFocusResponder) -> Bool {
        guard !shouldYieldShortcut(event), let editorView = editorView as? EditorNSView else { return false }
        syncExtensionCardFocus()
        guard observedExtensionResponder === responder, let focus = observedExtensionFocus else { return false }
        // Do not let a key overtake an observation that could not be queued.
        guard reportedExtensionFocus == focus else { return true }
        if event.type == .keyUp {
            editorView.keyUp(with: event)
        } else if let sequence = editorView.sendExtensionCardKey(event),
                  event.keyCode == 53,
                  event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty {
            pendingExtensionEscape = sequence
        }
        return true
    }

    /// Called only after publication of an applied frame, not after decoding or rejection.
    package func settleExtensionEscape(inputSequence: UInt32) {
        syncExtensionCardFocus()
        guard let sequence = pendingExtensionEscape, inputSequence != 0,
              Int32(bitPattern: inputSequence &- sequence) >= 0,
              let editorView = editorView as? EditorNSView,
              let focus = observedExtensionFocus else { return }

        let state = editorView.dispatcher.guiState
        switch focus {
        case .card(let offer):
            guard state.extensionPanelsState.cards.contains(where: { $0.offer == offer && !$0.focused }) else { return }
        case .rail(let offer):
            guard state.extensionSidebarsState.orderedStates.contains(where: {
                $0.list.offer == offer && !$0.list.focused
            }) else { return }
        }
        pendingExtensionEscape = nil
        returnFocusFromNativePanel()
    }

    private var committedOwnerAllowsPanelFocus: Bool {
        guard let owner = decodedOwner else { return true }
        return !owner.ownsBlockingOverlay
    }

    package func cycleNativePanelFocus(reverse: Bool) -> Bool {
        guard nativeModalDepth == 0,
              committedOwnerAllowsPanelFocus,
              let window = attachedWindow,
              let editor = editorView,
              editor.window === window
        else { return false }

        var stops: [NativePanelFocusKind?] = [nil]
        if let sidebar = sidebarPanel, (sidebar as? NSView)?.window === window, sidebar.hasFocusableControls {
            stops.append(.sidebar)
        }
        if let sidebar = trailingSidebarPanel, (sidebar as? NSView)?.window === window, sidebar.hasFocusableControls {
            stops.append(.trailingSidebar)
        }
        if let timeline = editTimelinePanel, (timeline as? NSView)?.window === window, timeline.hasFocusableControls {
            stops.append(.editTimeline)
        }
        for cardID in extensionPanels.keys.sorted() {
            if let panel = extensionPanels[cardID]?.responder, (panel as? NSView)?.window === window, panel.hasFocusableControls {
                stops.append(.extensionPanel(cardID: cardID))
            }
        }
        if let agentChat = agentChatPanel, (agentChat as? NSView)?.window === window, agentChat.hasFocusableControls {
            stops.append(.agentChat)
        }
        if let workingFolder = agentWorkingFolderPanel, (workingFolder as? NSView)?.window === window, workingFolder.hasFocusableControls {
            stops.append(.agentWorkingFolder)
        }
        if let peek = subagentPeekPanel, (peek as? NSView)?.window === window, peek.hasFocusableControls {
            stops.append(.subagentPeek)
        }
        if let errorRecovery = agentErrorRecoveryPanel, (errorRecovery as? NSView)?.window === window, errorRecovery.hasFocusableControls {
            stops.append(.agentErrorRecovery)
        }
        guard stops.count > 1 else { return false }
        pendingMarkedRail = nil

        let currentIndex = stops.firstIndex { kind in
            guard let kind, let responder = panelResponder(for: kind) else { return false }
            return hasFocus(responder, in: window)
        } ?? 0
        let nextIndex = reverse
            ? (currentIndex + stops.count - 1) % stops.count
            : (currentIndex + 1) % stops.count
        let targetKind = stops[nextIndex]

        if let current = stops[currentIndex], current != activeNativePanel {
            panelResponder(for: current)?.exitPanelFocus()
        }
        clearActiveNativePanel()

        if let targetKind, let responder = panelResponder(for: targetKind) {
            activeNativePanel = targetKind
            applyingOwner = true
            let applied = Self.applyFirstResponder(responder, in: window)
            applyingOwner = false
            syncExtensionCardFocus()
            if applied {
                responder.enterPanelFocus(fromEnd: reverse)
                return true
            }
            activeNativePanel = nil
            return false
        }

        activeNativePanel = nil
        return focusEditor(editor, in: window)
    }

    private func focusEditor(_ editor: NSView, in window: NSWindow) -> Bool {
        applyingOwner = true
        let applied = Self.applyFirstResponder(editor, in: window)
        applyingOwner = false
        syncExtensionCardFocus()
        if applied { (editor as? any EditorFocusReceiving)?.editorFocusDidApply() }
        return applied
    }

    package func returnFocusFromNativePanel() {
        let returningFromCard = focusedExtensionPanel != nil
        guard activeNativePanel != nil || returningFromCard else { return }
        pendingMarkedRail = nil
        clearActiveNativePanel()
        if returningFromCard, nativeModalDepth == 0, committedOwnerAllowsPanelFocus,
           let window = attachedWindow, let editor = editorView, editor.window === window {
            _ = focusEditor(editor, in: window)
        } else {
            applyDecodedOwner()
            syncExtensionCardFocus()
        }
    }

    private func panelResponder(for kind: NativePanelFocusKind) -> (any NativePanelFocusResponder)? {
        switch kind {
        case .sidebar: return sidebarPanel
        case .trailingSidebar: return trailingSidebarPanel
        case .editTimeline: return editTimelinePanel
        case .extensionPanel(let cardID): return extensionPanels[cardID]?.responder
        case .agentChat: return agentChatPanel
        case .agentWorkingFolder: return agentWorkingFolderPanel
        case .subagentPeek: return subagentPeekPanel
        case .agentErrorRecovery: return agentErrorRecoveryPanel
        }
    }

    private func clearActiveNativePanel() {
        guard let active = activeNativePanel else { return }
        activeNativePanel = nil
        panelResponder(for: active)?.exitPanelFocus()
    }

    private func activeNativePanelHoldsFocus(in window: NSWindow) -> Bool {
        guard let active = activeNativePanel,
              let responder = panelResponder(for: active),
              (responder as? NSView)?.window === window
        else { return false }
        return hasFocus(responder, in: window)
    }

    /// Retries after the native field editor has finished its end-editing notification.
    package func nativeTextEditingDidEnd() {
        scheduleDeferredReclaim()
    }

    /// Registers a modal chrome key handler (such as onboarding traversal) keyed by identity
    /// so an old view dismantling cannot clear its replacement.
    package func registerModalKeyHandler(_ id: UUID, accessibilityTarget: AnyObject?, handler: @escaping @MainActor (NSEvent) -> Bool) {
        pendingMarkedRail = nil
        modalKeyHandlerID = id
        modalKeyHandler = handler
        syncExtensionCardFocus()
        (editorView as? EditorNSView)?.enterModalAccessibility(target: accessibilityTarget)
    }

    /// Removes the modal chrome key handler only if it still belongs to `id`.
    package func unregisterModalKeyHandler(_ id: UUID) {
        guard modalKeyHandlerID == id else { return }
        modalKeyHandlerID = nil
        modalKeyHandler = nil
        syncExtensionCardFocus()
        (editorView as? EditorNSView)?.exitModalAccessibility()
    }

    /// Gives an active modal chrome overlay first crack at non-system, non-field-editor key downs.
    package func handleModalKeyDown(_ event: NSEvent) -> Bool {
        guard nativeModalDepth == 0,
              event.type == .keyDown,
              !shouldYieldShortcut(event),
              !nativeTextEditingIsActive(),
              let handler = modalKeyHandler else { return false }
        return handler(event)
    }

    /// Selection is native, but hover navigation and dismissal still go to the editor's committed route.
    package func routeHoverSelectionKey(_ event: NSEvent, from document: NSView) -> Bool {
        guard nativeModalDepth == 0,
              decodedOwner?.retainsNativeHoverSelection == true,
              let window = attachedWindow, window.firstResponder === document,
              document.window === window, event.windowNumber == window.windowNumber,
              let editor = editorView as? EditorNSView, editor.window === window else { return false }

        switch event.type {
        case .keyDown:
            guard !shouldYieldShortcut(event) else { return false }
            editor.keyDown(with: event)
        case .keyUp:
            editor.keyUp(with: event)
        case .flagsChanged:
            editor.flagsChanged(with: event)
        default:
            return false
        }
        return true
    }

    isolated deinit {
        firstResponderTask?.cancel()
        firstResponderTask = nil
        extensionCardFocusObservation?.cancel()
        windowUpdateTask?.cancel()
        applicationActivationTask?.cancel()
        deferredReclaimTask?.cancel()
        removeWindowEventMonitor()
    }

    /// Attaches the policy to the editor's current window and installs its focus hooks.
    package func attach(to window: NSWindow) {
        guard attachedWindow !== window else {
            applyDecodedOwner()
            return
        }

        detach()
        attachedWindow = window
        applyDecodedOwner()
        extensionCardFocusObservation = window.publisher(for: \.firstResponder, options: [.new]).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.syncExtensionCardFocus() }
        }
        firstResponderTask = Task { @MainActor [weak self, weak window] in
            guard let window else { return }
            for await _ in window.publisher(for: \.firstResponder, options: [.new]).values {
                guard let self else { return }
                self.recordFirstResponderEvent()
                self.windowFirstResponderDidChange()
            }
        }
        windowUpdateTask = Task { @MainActor [weak self, weak window] in
            guard let window else { return }
            for await _ in NotificationCenter.default.notifications(named: NSWindow.didUpdateNotification, object: window) {
                guard let self else { return }
                self.applyDecodedOwner()
            }
        }
        applicationActivationTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: NSApplication.didBecomeActiveNotification,
                object: NSApp
            ) {
                guard let self else { return }
                self.applicationDidBecomeActive()
            }
        }
        installWindowEventMonitor()
        scheduleDeferredReclaim()
    }

    /// Detaches all focus hooks and invalidates work queued for the old window.
    package func detach() {
        attachedWindow?.initialFirstResponder = nil
        firstResponderTask?.cancel()
        firstResponderTask = nil
        extensionCardFocusObservation?.cancel()
        extensionCardFocusObservation = nil
        windowUpdateTask?.cancel()
        windowUpdateTask = nil
        applicationActivationTask?.cancel()
        applicationActivationTask = nil
        deferredReclaimTask?.cancel()
        deferredReclaimTask = nil
        removeWindowEventMonitor()
        attachedWindow = nil
        windowResignedKey = false
        syncExtensionCardFocus()
        activeNativePanel = nil
        pendingMarkedRail = nil
        leftMouseDownActive = false
        nativeSelectionSurface = nil
        presentationFocusRequested = false
    }

    /// Rechecks editor focus after SwiftUI updates its hosted AppKit hierarchy.
    package func swiftUIUpdateDidOccur() {
        scheduleDeferredReclaim()
    }

    /// Records native state when the first render frame reaches the application.
    package func firstFrameDidRender() {
        recordFocusDiagnostic(point: "first-frame")
        applyDecodedOwner()
    }

    /// Reclaims the decoded owner after the attached window becomes key.
    package func windowDidBecomeKey() {
        windowResignedKey = false
        recordFocusDiagnostic(point: "window-did-become-key")
        applyDecodedOwner()
        syncExtensionCardFocus()
        reconcileRequestedPresentationFocus()
        scheduleDeferredReclaim()
    }

    package func windowDidResignKey() {
        windowResignedKey = true
        syncExtensionCardFocus()
    }

    /// Reapplies the decoded owner when a pointer interaction returns to the editor.
    package func pointerReturnedToEditor() {
        pendingMarkedRail = nil
        clearActiveNativePanel()
        let focusedLocal = localTextField
        localTextFieldWantsFocus = false
        if nativeModalDepth == 0, let window = attachedWindow {
            if let focusedLocal, hasFocus(focusedLocal, in: window) {
                localTextField = nil
                window.endEditing(for: focusedLocal)
            } else if decodedOwner?.responderKind == .editorView,
                      NativeTextCommandRouter.isNativeCopySelectionResponder(window.firstResponder),
                      let editorView, editorView.window === window {
                nativeSelectionSurface = nil
                applyingOwner = true
                let applied = Self.applyFirstResponder(editorView, in: window)
                applyingOwner = false
                if applied { (editorView as? any EditorFocusReceiving)?.editorFocusDidApply() }
            }
        }
        applyDecodedOwner()
    }

    /// Reclaims the decoded owner after AppKit completes a file-drop interaction.
    package func fileDropDidComplete() {
        scheduleDeferredReclaim()
    }

    /// Suspends owner application while an AppKit sheet or modal panel owns focus.
    package func beginNativeModal() {
        pendingMarkedRail = nil
        nativeModalDepth += 1
        syncExtensionCardFocus()
        deferredReclaimTask?.cancel()
        deferredReclaimTask = nil
    }

    /// Ends one native modal scope and restores the named responder when the last scope closes.
    package func endNativeModalAndRestore() {
        nativeModalDepth = max(0, nativeModalDepth - 1)
        guard nativeModalDepth == 0 else { return }
        restoreAfterNativeModal()
        syncExtensionCardFocus()
    }

    /// Brings the window forward and restores the decoded owner after a native modal closes.
    package func restoreAfterNativeModal() {
        guard let window = attachedWindow else { return }
        // Prepare an offscreen window's committed initial responder before AppKit orders it and chooses a field of its own.
        // Otherwise that incidental field editor looks like native editing and correctly blocks the subsequent owner application.
        // Visible non-key windows still defer here until ordering delivers the real key-window event.
        applyDecodedOwner()
        window.makeKeyAndOrderFront(nil)
        applyDecodedOwner()
    }

    /// Updates overlay key routing and reapplies the decoded owner.
    package func agentOverlayVisibilityDidChange(_ visible: Bool) {
        guard agentOverlayVisible != visible else { return }
        agentOverlayVisible = visible
        applyDecodedOwner()
        if !visible {
            scheduleDeferredReclaim()
        }
    }

    /// Returns true while AppKit's native field editor owns text input or IME composition.
    func nativeTextEditingIsActive() -> Bool {
        guard let window = attachedWindow else { return false }
        return window.firstResponder is NSText
    }

    /// Activates the window without overriding the owner named by the BEAM.
    func requestAccessibilityFocus() -> Bool {
        guard let window = attachedWindow else { return false }
        activateAndOrderFront(window)
        applyDecodedOwner()
        return NSApp.isActive && window.isKeyWindow && decodedResponderHasFocus()
    }

    /// Activates the app and returns whether the requested editor focus postcondition now holds.
    package func requestPresentationFocus() -> Bool {
        recordFocusDiagnostic(point: "presentation-focus-request")
        guard nativeModalDepth == 0 else {
            recordFocusDiagnostic(point: "presentation-focus-result", requestResult: false)
            return false
        }
        guard let window = attachedWindow,
              editorView?.window === window
        else {
            recordFocusDiagnostic(point: "presentation-focus-result", requestResult: false)
            return false
        }
        presentationFocusRequested = true
        activateAndOrderFront(window)
        applyDecodedOwner()
        reconcileRequestedPresentationFocus()
        let result = presentationFocusReady()
        recordFocusDiagnostic(point: "presentation-focus-result", requestResult: result)
        return result
    }

    private func activateAndOrderFront(_ window: NSWindow) {
#if DEBUG
        guard activatesApplication else { return }
#endif
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Verifies the named responder postcondition required by a native open receipt.
    func presentationFocusReady() -> Bool {
        guard nativeModalDepth == 0,
              let window = attachedWindow,
              window.isVisible, !window.isMiniaturized,
              NSApp.isActive, window.isKeyWindow
        else { return false }
        applyDecodedOwner()
        return decodedResponderHasFocus()
    }

    /// Returns focus from a read-only native text selection to the editor on Escape or ordinary keys so Vim/CUA typing never gets trapped.
    package func routeNativeSelectionKeyEvent(_ event: NSEvent) -> NSEvent? {
        guard nativeModalDepth == 0,
              event.type == .keyDown,
              let window = attachedWindow,
              event.windowNumber == window.windowNumber,
              decodedOwner?.retainsNativeTextSelection == true,
              NativeTextCommandRouter.isNativeCopySelectionResponder(window.firstResponder),
              !shouldYieldShortcut(event),
              let editorView, editorView.window === window
        else {
            return event
        }
        leftMouseDownActive = false
        nativeSelectionSurface = nil
        applyingOwner = true
        let applied = Self.applyFirstResponder(editorView, in: window)
        applyingOwner = false
        if applied { (editorView as? any EditorFocusReceiving)?.editorFocusDidApply() }
        editorView.keyDown(with: event)
        return nil
    }

    /// Routes one overlay event through the editor's existing responder methods when policy permits.
    package func routeAgentOverlayEvent(_ event: NSEvent) -> NSEvent? {
        guard nativeModalDepth == 0,
              agentOverlayVisible,
              let window = attachedWindow,
              let editorView = editorView as? EditorNSView,
              editorView.window === window
        else {
            return event
        }
        if event.windowNumber != window.windowNumber {
            return event
        }
        if event.type == .keyDown, shouldYieldShortcut(event) {
            return event
        }
        if nativeTextEditingIsActive() || activeNativePanelHoldsFocus(in: window) {
            return event
        }

        switch event.type {
        case .keyDown:
            editorView.keyDown(with: event)
        case .keyUp:
            editorView.keyUp(with: event)
        case .flagsChanged:
            editorView.flagsChanged(with: event)
        default:
            return event
        }
        return nil
    }

    /// Text shortcuts belong to the menu's key route while it owns the editor
    /// responder. Keep yielding actual application and window commands to AppKit.
    func shouldYieldShortcut(_ event: NSEvent) -> Bool {
        if decodedOwner?.ownsActMenu == true {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
            let key = event.charactersIgnoringModifiers?.lowercased()
            if modifiers == .command {
                switch key {
                case "a", "c", "v", "x", "z": return false
                default: break
                }
            } else if modifiers == [.command, .shift] {
                switch key {
                case "z": return false
                default: break
                }
            }
        }
        return Self.shouldYieldSystemCommandShortcut(event)
    }

    /// Returns true for shortcuts that AppKit or the menu bar must handle.
    package static func shouldYieldSystemCommandShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        let key = event.charactersIgnoringModifiers?.lowercased()

        if modifiers == .command {
            switch key {
            // "[" and "]" are the Go menu's Back and Forward, the macOS aliases of ⌃O and ⌃I.
            case "q", "h", "m", "n", "o", "p", "s", "w", "z", "x", "c", "v", "a", "f", "b", ",", "=", "+", "-", "0", "[", "]":
                return true
            default:
                return false
            }
        }

        if modifiers == [.command, .shift] {
            switch key {
            case "n", "p", "r", "s", "z", "=", "+":
                return true
            default:
                return false
            }
        }

        if modifiers == [.command, .control] {
            return key == "f"
        }

        return false
    }

    /// Suspends until every queued deferred reclaim has run or been cancelled.
    /// A reclaim scheduled while waiting is awaited too, so callers observe the retry causally rather than by counting scheduler turns.
    package func deferredReclaimSettled() async {
        while let task = deferredReclaimTask {
            await task.value
            if deferredReclaimTask == task { return }
        }
    }

    private func scheduleDeferredReclaim() {
        guard nativeModalDepth == 0 else { return }
        deferredReclaimTask?.cancel()
        deferredReclaimsScheduled += 1
        deferredReclaimTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.applyDecodedOwner()
        }
    }

    private func applicationDidBecomeActive() {
        recordFocusDiagnostic(point: "application-did-become-active")
        reconcileRequestedPresentationFocus()
        applyDecodedOwner()
    }

    private func recordFirstResponderEvent() {
        if firstResponderEventCount < Self.maximumLoggedFirstResponderEvents + 1 {
            firstResponderEventCount += 1
        }
        guard firstResponderEventCount <= Self.maximumLoggedFirstResponderEvents else { return }
        recordFocusDiagnostic(point: "first-responder-publisher-event")
    }

    private func recordFocusDiagnostic(point: String, requestResult: Bool? = nil) {
        focusDiagnosticLog.record(
            point: point,
            applicationIsActive: NSApp.isActive,
            window: attachedWindow,
            editorView: editorView,
            nativeModalDepth: nativeModalDepth,
            presentationFocusRequested: presentationFocusRequested,
            firstResponderEventCount: firstResponderEventCount,
            committedOwner: decodedOwner,
            resolvedKind: attachedWindow.flatMap { resolvedKind(in: $0) },
            requestResult: requestResult
        )
    }

    private func windowFirstResponderDidChange() {
        if !applyingOwner {
            if let window = attachedWindow, activeNativePanel != nil {
                if activeNativePanelHoldsFocus(in: window) {
                    return
                }
                clearActiveNativePanel()
            }
            applyDecodedOwner()
        }
        guard presentationFocusRequested, presentationFocusReady(),
              let editorView = editorView as? EditorNSView else { return }
        presentationFocusRequested = false
        editorView.nativeApplicationFocusDidSettle()
    }

    private func reconcileRequestedPresentationFocus() {
        guard presentationFocusRequested,
              presentationFocusReady(),
              let editorView = editorView as? EditorNSView
        else { return }
        presentationFocusRequested = false
        editorView.nativeApplicationFocusDidSettle()
    }

    private func responder(for kind: Wire.FocusOwner.Responder) -> NSResponder? {
        switch kind {
        case .editorView: return editorView
        case .pickerQuery: return pickerQuery
        case .searchQuery: return searchQuery
        case .inlineEdit: return inlineEdit
        }
    }

    private func responderForDecodedOwner() -> NSResponder? {
        guard let kind = decodedOwner?.responderKind else { return nil }
        return responder(for: kind)
    }

    private func hasFocus(_ responder: NSResponder, in window: NSWindow) -> Bool {
        if window.firstResponder === responder { return true }
        guard let field = responder as? NSTextField, let editor = field.currentEditor() else { return false }
        return window.firstResponder === editor
    }

    private func decodedResponderHasFocus() -> Bool {
        guard let window = attachedWindow, let responder = responderForDecodedOwner() else { return false }
        return hasFocus(responder, in: window)
    }

    /// A failed launch has no decoded owner. The log and its sheet each register
    /// in their own window, without activating the application or the editor.
    static func registerStartupText(_ text: StartupText.Document) {
        guard let window = text.window, text.active else { return }
        if window.firstResponder === text || applyFirstResponder(text, in: window) {
            Task { @MainActor [weak text] in
                if let text { text.editing?.changed(text) }
            }
        }
    }

    private static func applyFirstResponder(_ responder: NSResponder, in window: NSWindow) -> Bool {
        window.makeFirstResponder(responder)
    }

    private func applyMarkedRail(in window: NSWindow) -> Bool {
        guard let target = pendingMarkedRail, nativeModalDepth == 0, modalKeyHandlerID == nil,
              window.attachedSheet == nil, committedOwnerAllowsPanelFocus,
              let responder = panelResponder(for: target.kind) as? StructuredListKeyboardResponder,
              responder.extensionRailFocusOffer == target.offer,
              responder.window === window, !responder.isHiddenOrHasHiddenAncestor,
              !responder.visibleRect.isEmpty else { return false }
        let alreadyFocused = hasFocus(responder, in: window)
        guard alreadyFocused || resolvedKind(in: window, forMarkedRail: true) == .editorView else { return false }
        let targets = responder.focusableTargets
        guard !targets.isEmpty else { return false }

        if !alreadyFocused {
            let previous = focusedExtensionPanel
            applyingOwner = true
            let applied = Self.applyFirstResponder(responder, in: window)
            applyingOwner = false
            guard applied else { return false }
            if let previous, activeNativePanel.flatMap({ panelResponder(for: $0) }) !== previous {
                previous.exitPanelFocus()
            }
            if activeNativePanel != target.kind { clearActiveNativePanel() }
        }
        activeNativePanel = target.kind
        pendingMarkedRail = nil
        responder.enterCommittedRailFocus(targets: targets)
        syncExtensionCardFocus()
        return true
    }

    /// The only native first-responder writer. Missing fields and text/modal leases
    /// retain the latest owner until registration or a lifecycle retry can apply it.
    private func applyDecodedOwner() {
        guard !applyingOwner, decodedOwner != nil else { return }
        pendingOwnerApply = true
        guard let window = attachedWindow else {
            syncPromptControlsSuspended()
            return
        }
        if applyMarkedRail(in: window)
            || (pendingMarkedRail == nil && activeNativePanelHoldsFocus(in: window)) {
            pendingOwnerApply = false
            syncPromptControlsSuspended()
            return
        }
        if activeNativePanel != nil {
            clearActiveNativePanel()
        }
        let target: (responder: NSResponder, view: NSView)?
        if localTextFieldWantsFocus,
           nativeModalDepth == 0,
           window.isKeyWindow || !window.isVisible,
           decodedOwner?.responderKind == .editorView,
           let local = localTextField,
           let localView = local as? NSView,
           localView.window === window {
            target = (local, localView)
        } else if let kind = resolvedKind(in: window),
                  let responder = responder(for: kind),
                  let view = responder as? NSView,
                  view.window === window {
            target = (responder, view)
        } else {
            target = nil
        }
        guard let target else {
            syncPromptControlsSuspended()
            return
        }
        let responder = target.responder
        let view = target.view
        if hasFocus(responder, in: window) {
            nativeSelectionSurface = nil
            pendingOwnerApply = false
            syncPromptControlsSuspended()
            (responder as? any EditorFocusReceiving)?.editorFocusDidApply()
            return
        }
        applyingOwner = true
        window.initialFirstResponder = view
        let applied = Self.applyFirstResponder(responder, in: window)
        if applied {
            nativeSelectionSurface = nil
            (responder as? any EditorFocusReceiving)?.editorFocusDidApply()
        }
        applyingOwner = false
        pendingOwnerApply = !applied
        syncPromptControlsSuspended()
    }

    private func syncPromptControlsSuspended() {
        guard decodedOwner?.ownsPrompt == true else {
            focusOwnerState.publishPromptSuspended(false)
            return
        }
        let composing = attachedWindow.map { ($0.firstResponder as? NSTextView)?.hasMarkedText() == true } ?? false
        focusOwnerState.publishPromptSuspended(!composing)
    }

    private func hasAvailableNativeCopySelection(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        return NativeTextCommandRouter.isAvailable(.copy, to: responder) { selector, target in
            NSApp.target(forAction: selector, to: target, from: nil)
        }
    }

    private func resolvedKind(in window: NSWindow, forMarkedRail: Bool = false) -> Wire.FocusOwner.Responder? {
        let alreadyFocused = responderForDecodedOwner().map { hasFocus($0, in: window) } ?? false
        // A mounted picker or search toolbar field (Find or Replace) can hand focus to the Act menu.
        // Search toolbar fields and File Tree inline rename hand focus
        // to a BEAM prompt modal (such as New Project). Never interrupt marked IME text or unrelated fields.
        let searchHasFocus = searchQuery.map { hasFocus($0, in: window) } == true
        let searchReplaceHasFocus = SearchToolbar.isReplaceFieldResponder(window.firstResponder)
        let inlineEditHasFocus = inlineEdit.map { hasFocus($0, in: window) } == true
        let pickerHasFocus = pickerQuery.map { hasFocus($0, in: window) } == true
        let searchToolbarHasFocus = searchHasFocus || searchReplaceHasFocus
        let promptFieldHasFocus = searchToolbarHasFocus || inlineEditHasFocus
        // A committed rail restoration can reclaim the dismissed picker's field
        // before SwiftUI dismantles it, but not while AppKit has marked text.
        let releasedPickerHandsOff = forMarkedRail && decodedOwner?.ownsPicker == false && pickerHasFocus
        let overlayFieldHandsOff = ((decodedOwner?.ownsActMenu == true && (pickerHasFocus || searchToolbarHasFocus))
            || (decodedOwner?.ownsPrompt == true && promptFieldHasFocus) || releasedPickerHandsOff)
            && (window.firstResponder as? NSTextView)?.hasMarkedText() != true
        let hoverHandsOff = decodedOwner?.retainsNativeHoverSelection == false
            && PopoverCardView.isNativeDocumentResponder(window.firstResponder)
        let dragInProgress = leftMouseDownActive || (NSEvent.pressedMouseButtons & 1) != 0
        let nativeSelectionActive = NativeTextCommandRouter.isNativeCopySelectionResponder(window.firstResponder)
            && (dragInProgress || hasAvailableNativeCopySelection(window.firstResponder))
        let nativeSelectionRetained: Bool
        if nativeSelectionActive, let owner = decodedOwner, owner.retainsNativeTextSelection {
            if nativeSelectionSurface == nil {
                nativeSelectionSurface = owner.surface
            }
            nativeSelectionRetained = nativeSelectionSurface == owner.surface
        } else {
            if !nativeSelectionActive {
                nativeSelectionSurface = nil
            }
            nativeSelectionRetained = false
        }
#if DEBUG
        let drivenWindow = !activatesApplication
#else
        let drivenWindow = false
#endif
        return FocusResolution.resolve(
            committed: decodedOwner,
            lifecycle: FocusLifecycleState(
                nativeModalDepth: nativeModalDepth,
                // Offscreen hierarchies may prepare their initial responder;
                // A driven window receives synthetic events without becoming key.
                windowIsKey: window.isKeyWindow || !window.isVisible || drivenWindow,
                nativeTextEditingActive: (editorView as? EditorNSView)?.hasMarkedText() == true
                    || (nativeTextEditingIsActive() && !alreadyFocused && !overlayFieldHandsOff && !hoverHandsOff)
                    || nativeSelectionRetained
            )
        )
    }

    private func installWindowEventMonitor() {
        guard let editorView = editorView as? EditorNSView else { return }
        windowEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
            .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
        ]) { [weak self, weak editorView] event in
            guard let self else { return event }
            switch event.type {
            case .keyDown:
                if let window = self.attachedWindow,
                   event.windowNumber == window.windowNumber,
                   self.handleModalKeyDown(event) {
                    return nil
                }
                guard let forwarded = self.routeNativeSelectionKeyEvent(event) else {
                    return nil
                }
                return self.routeAgentOverlayEvent(forwarded)
            case .keyUp, .flagsChanged:
                return self.routeAgentOverlayEvent(event)
            case .leftMouseDown:
                if let window = self.attachedWindow, event.window === window {
                    self.pendingMarkedRail = nil
                    self.leftMouseDownActive = true
                    if editorView?.window === window {
                        editorView?.retireEarlyKeyOffer()
                    }
                }
                return event
            case .leftMouseUp:
                if let window = self.attachedWindow, event.window === window {
                    self.leftMouseDownActive = false
                    if NativeTextCommandRouter.isNativeCopySelectionResponder(window.firstResponder) {
                        self.scheduleDeferredReclaim()
                    }
                    if editorView?.window === window {
                        editorView?.retireEarlyKeyOffer()
                    }
                }
                return event
            default:
                // Native chrome shares this window but does not call the editor's mouse handlers.
                // Fence real pointer input before either surface can emit unsequenced work.
                if let window = self.attachedWindow, event.window === window, editorView?.window === window,
                   event.type != .scrollWheel || event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
                    editorView?.retireEarlyKeyOffer()
                }
                return event
            }
        }
    }

    private func removeWindowEventMonitor() {
        guard let windowEventMonitor else { return }
        NSEvent.removeMonitor(windowEventMonitor)
        self.windowEventMonitor = nil
    }
}

@MainActor
private final class EditorFocusDiagnosticLog {
    private static let environmentKey = "MINGA_AX_FOCUS_LOG"
    private static let maximumRecords = 64

    private let outputURL: URL?
    private var records: [Record] = []

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment["MINGA_AX_ISOLATED_RUN"] == "1",
              let path = environment[Self.environmentKey],
              path.hasPrefix("/")
        else {
            outputURL = nil
            return
        }
        outputURL = URL(fileURLWithPath: path)
    }

    func record(
        point: String,
        applicationIsActive: Bool,
        window: NSWindow?,
        editorView: NSView?,
        nativeModalDepth: Int,
        presentationFocusRequested: Bool,
        firstResponderEventCount: Int,
        committedOwner: Wire.FocusOwner?,
        resolvedKind: Wire.FocusOwner.Responder?,
        requestResult: Bool?
    ) {
        guard let outputURL, records.count < Self.maximumRecords else { return }
        let responder = window?.firstResponder
        records.append(
            Record(
                sequence: records.count + 1,
                point: point,
                applicationIsActive: applicationIsActive,
                windowAttached: window != nil,
                windowMatchesEditor: editorView?.window === window,
                windowIsVisible: window?.isVisible,
                windowIsMiniaturized: window?.isMiniaturized,
                windowIsKey: window?.isKeyWindow,
                responderType: responder.map { String(reflecting: type(of: $0)) },
                responderIdentity: responder.map { String(describing: ObjectIdentifier($0)) },
                editorIdentity: editorView.map { String(describing: ObjectIdentifier($0)) },
                responderIsEditor: responder === editorView,
                responderIsNativeText: responder is NSText,
                nativeModalDepth: nativeModalDepth,
                presentationFocusRequested: presentationFocusRequested,
                firstResponderEventCount: firstResponderEventCount,
                committedOwner: committedOwner.map {
                    "\($0.responder):\($0.surface):\($0.windowID):\($0.generation)"
                },
                resolvedKind: resolvedKind.map { String(describing: $0) },
                requestResult: requestResult
            )
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(records).write(to: outputURL, options: .atomic)
        } catch {
            PortLogger.report(.error, "Accessibility focus diagnostic write failed", to: focusLogger, privateDetail: error.localizedDescription)
        }
    }

    private struct Record: Encodable {
        let sequence: Int
        let point: String
        let applicationIsActive: Bool
        let windowAttached: Bool
        let windowMatchesEditor: Bool
        let windowIsVisible: Bool?
        let windowIsMiniaturized: Bool?
        let windowIsKey: Bool?
        let responderType: String?
        let responderIdentity: String?
        let editorIdentity: String?
        let responderIsEditor: Bool
        let responderIsNativeText: Bool
        let nativeModalDepth: Int
        let presentationFocusRequested: Bool
        let firstResponderEventCount: Int
        let committedOwner: String?
        let resolvedKind: String?
        let requestResult: Bool?
    }
}
