import MingaUI
import AppKit
import SwiftUI
import os
import Synchronization
import MetalKit
import MingaProtocol

@MainActor
extension EditorNSView {
    // MARK: - Keyboard

    /// Returns true for shortcuts that the menu bar or AppKit should handle
    /// instead of being sent directly to the BEAM. The menu action sends
    /// the appropriate command to the BEAM, so the end result is the same
    /// but the menu item highlights visually.
    package static func shouldYieldSystemCommandShortcut(_ event: NSEvent) -> Bool {
        EditorFocusPolicy.shouldYieldSystemCommandShortcut(event)
    }

    /// Only application-level shortcuts and Paste/Zoom yield to AppKit while the New Project modal owns input;
    /// editor and window menu shortcuts (such as ⇧⌘N or ⌘N) route to the modal so they neither dispatch behind it nor beep.
    package static func shouldYieldModalSystemShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if modifiers == .command {
            switch event.charactersIgnoringModifiers {
            case "q", "h", "m", ",", "v", "=", "+", "-", "0":
                return true
            default:
                return false
            }
        }

        if modifiers == [.command, .shift] {
            switch event.charactersIgnoringModifiers {
            case "=", "+":
                return true
            default:
                return false
            }
        }

        if modifiers == [.command, .control] {
            return event.charactersIgnoringModifiers == "f"
        }

        return false
    }

    /// Intercept key equivalents (Cmd+key, etc.) before AppKit/SwiftUI
    /// can consume them for menus or focus navigation.
    ///
    /// Bare Cmd+Q (Quit), Cmd+H (Hide), and Cmd+M (Minimize) are returned
    /// to the system so macOS platform conventions work as expected.
    /// Modified variants (Cmd+Shift+M, Cmd+Option+Q, etc.) still route
    /// to the BEAM so user keybindings work.
    package override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // When a field editor (NSTextView) is active (e.g., workspace rename
        // TextField, or any SwiftUI text input), yield so the field editor
        // handles Cmd+A, Cmd+C, Cmd+Z, etc. through the normal responder chain.
        if focusPolicy.nativeTextEditingIsActive() || focusPolicy.extensionCardHasNativeFocus {
            return false
        }

        if dispatcher.guiState.newProjectModalState.visible {
            if Self.shouldYieldModalSystemShortcut(event) {
                return false
            }
            keyDown(with: event)
            return true
        }

        if focusPolicy.shouldYieldShortcut(event) {
            return false
        }

        keyDown(with: event)
        return true
    }

    /// Sends a physical key from an extension panel using the ordered editor encoder.
    package func sendExtensionCardKey(_ event: NSEvent) -> UInt32? {
        var modifiers = KeyPressIdentity.modifierBits(from: event.modifierFlags)
        if event.keyCode == 53 && modifiers == 0 {
            // Mark a held Space spent, but let ordered Escape decide what it cancels.
            _ = spaceLeader.keyDown(codepoint: 27, modifiers: 0)
        } else if handleSpaceLeaderKeyDown(event, modifiers: modifiers, interceptSpace: !spaceLeaderShouldTreatSpaceLiterally()) {
            return nil
        }
        let codepoint: UInt32
        if let named = KeyPressIdentity.namedCodepoint(event.keyCode) {
            codepoint = named
        } else {
            let characters: String?
            if modifiers & ~0x01 != 0 {
                characters = (event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers)?.lowercased()
            } else {
                characters = event.characters
                modifiers = 0
            }
            guard let scalar = characters?.unicodeScalars.first, !CharacterSet.controlCharacters.contains(scalar) else { return nil }
            codepoint = scalar.value
        }
        recoveryManager?.onKeySent()
        let sequence = dispatcher.latency.stamp()
#if MINGA_VISIBLE_RESPONSE
        VisibleTrace.record(.key(input: sequence))
#endif
        let receipt = encoder.send(.keyPress(codepoint: codepoint, modifiers: modifiers, sequence: sequence, composerOffer: 0))
        guard receipt.wasAccepted else { return nil }
        noteAcceptedKeyForEarlyPresentation(sequence)
        return sequence
    }

    package override func keyDown(with event: NSEvent) {
        let handoff = keyDeliveryHandoff
        let previousGeneration = keyCaptureConnectionGeneration
        keyCaptureConnectionGeneration = inputConnectionGeneration
        handoff?.beginKeyCapture()
        defer {
            keyCaptureConnectionGeneration = previousGeneration
            handoff?.endKeyCapture()
        }
        dismissInlineObjectPreview()
        // A key acts on the layout the BEAM committed, so a fold in motion shows its final state first, as in the terminal.
        endFoldTransition()
        resetCursorBlink()
        if focusPolicy.handleModalKeyDown(event) {
            return
        }
        let mods = KeyPressIdentity.modifierBits(from: event.modifierFlags)
        let presentedOrigin = tasksPresentationOrigin(receivedAt: event.timestamp)
        if event.isARepeat && heldReviewKeys.contains(event.keyCode) { return }
        if !event.isARepeat { heldReviewKeys.remove(event.keyCode) }
        if event.isARepeat {
            if heldTasksKeys.contains(event.keyCode), presentedOrigin == nil { return }
        } else if presentedOrigin != nil {
            heldTasksKeys.insert(event.keyCode)
        } else {
            heldTasksKeys.remove(event.keyCode)
        }
        tasksKeyEvent = TasksKeyEvent(origin: event.isARepeat ? presentedOrigin?.withoutAuthority : presentedOrigin)
        defer { tasksKeyEvent = nil }

        if imeComposition.hasMarkedText && !imeCommitTargetIsCurrent {
            cancelIMEComposition()
            return
        }
        textInputCallbacksSuppressed = false

        if event.modifierFlags.contains(.control),
           event.charactersIgnoringModifiers == "g",
           recoveryManager?.handleCtrlG() == true
        {
            applySpaceLeader(spaceLeader.cancel())
            return
        }

        let focusOwner = focusPolicy.focusOwnerState.decodedOwner
        let ownsActMenu = focusOwner?.ownsActMenu == true

        if !ownsActMenu,
           focusOwner?.ownsPrompt != true,
           event.keyCode == 97,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           focusPolicy.cycleNativePanelFocus(reverse: event.modifierFlags.contains(.shift))
        {
            return
        }

        let interceptSpace = !ownsActMenu && !imeComposition.hasMarkedText && !spaceLeaderShouldTreatSpaceLiterally()
        if handleSpaceLeaderKeyDown(event, modifiers: mods, interceptSpace: interceptSpace) { return }

        // ── Cmd+V paste interception ──
        if !ownsActMenu, event.modifierFlags.contains(.command),
           let chars = event.charactersIgnoringModifiers,
           chars == "v"
        {
            encoder.send(.pasteSystemClipboard)
            return
        }

        // ── Cmd+G / Cmd+Shift+G: Find next/prev using Find Pasteboard ──
        if !ownsActMenu, !dispatcher.guiState.newProjectModalState.visible,
           event.modifierFlags.contains(.command),
           let chars = event.charactersIgnoringModifiers,
           chars == "g"
        {
            if let findText = NSPasteboard(name: .find).string(forType: .string), !findText.isEmpty {
                let direction: UInt8 = event.modifierFlags.contains(.shift) ? 1 : 0
                encoder.send(.findPasteboardSearch(text: findText, direction: direction))
            }
            return
        }

        if imeComposition.hasMarkedText,
           Self.routesToInputMethodDuringComposition(event)
        {
            handleInputMethodEvent(event)
            return
        }

        let minibuffer = dispatcher.guiState.minibufferState
        if focusOwner?.ownsPrompt == true, !dispatcher.guiState.newProjectModalState.visible,
           minibuffer.visible, minibuffer.mode == .reviewConfirm,
           !imeComposition.hasMarkedText, mods & ~0x01 == 0,
           let answer = event.characters?.lowercased(), answer == "y" || answer == "n" {
            if !event.isARepeat, let generation = minibuffer.presentedConfirmation(in: window, receivedAt: event.timestamp) {
                encoder.send(.semanticItemActivate(
                    surface: .commandCompletion, intent: 1, generation: generation,
                    itemID: Data((answer == "y" ? "Yes" : "No").utf8)
                ))
            }
            return
        }

        if !imeComposition.hasMarkedText, mods == 0, (event.keyCode == 36 || event.keyCode == 76),
           focusOwner?.ownsPrompt == true, !dispatcher.guiState.newProjectModalState.visible,
           minibuffer.isNewTask || minibuffer.presentedReview != nil {
            if !event.isARepeat, let generation = minibuffer.presentedReview {
                encoder.send(.semanticItemActivate(
                    surface: .commandCompletion, intent: 1, generation: generation,
                    itemID: Data((minibuffer.isNewTask ? "Start" : "Confirm").utf8)
                ))
            }
            return
        }

        if !imeComposition.hasMarkedText, mods & ~0x01 == 0,
           let intent = Self.reviewDecisionIntent(event.characters),
           let windowID = focusedReviewDecisionWindowID {
            heldReviewKeys.insert(event.keyCode)
            // The committed Review scope consumes decision keys even before its next draw.
            // No matching draw witness means no authority, not a raw editor key fallback.
            if !event.isARepeat,
               let review = dispatcher.guiState.taskReviewPaneState.presentedDecision(
                    windowID: windowID, intent: intent, in: window, receivedAt: event.timestamp) {
                recoveryManager?.onKeySent()
                encoder.send(.taskReviewAction(windowID: windowID, generation: review.generation,
                                               offer: review.offer, intent: intent))
            }
            return
        }

        if !imeComposition.hasMarkedText,
           focusPolicy.focusOwnerState.decodedOwner?.retainsNativeHoverSelection == true,
           dispatcher.guiState.hoverCardState.scrollFocusedDocument(event, in: window) {
            return
        }

        if !ownsActMenu, focusOwner?.ownsPrompt != true, focusOwner?.ownsOutputDrawer != true,
           focusOwner?.ownsSnapshotDrawer != true {
            dispatcher.previewAgentHelpNavigation(event, in: window)
            let peek = dispatcher.guiState.subagentPeekState
            if let pane = peek.metadata.pane, focusOwner?.ownsAgentConversation == true,
               focusOwner?.windowID == UInt32(pane.windowID) {
                peek.previewResultNavigation(event, in: window)
            }
        }

        // Special keys outside composition bypass IME.
        if let codepoint = KeyPressIdentity.namedCodepoint(event.keyCode) {
            if tasksKeyOrigin == nil, !ownsActMenu, focusOwner?.ownsSnapshotDrawer != true,
               handleSubagentPeekActivation(codepoint: codepoint, modifiers: mods) { return }
            sendKeyPress(codepoint: codepoint, modifiers: mods)
            return
        }

        // Control/Command key combinations bypass IME and go directly
        // to the BEAM. Without this, Ctrl+A, Ctrl+W, etc. lose their
        // modifier bits when routed through insertText.
        if event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command) {
            let isControl = event.modifierFlags.contains(.control)
            let textMods = isControl ? mods : mods & ~0x01
            let chars = isControl
                ? KeyPressIdentity.controlCharacters(from: event) : event.characters
            if let characters = chars, !characters.isEmpty {
                for scalar in characters.unicodeScalars {
                    sendKeyPress(codepoint: scalar.value, modifiers: textMods)
                }
            }
            return
        }

        // The named-key branch sends Option+Delete and Option+Arrows with the Option modifier bit.
        // Option+printable characters still go through IME for dead-key and accent support.

        // Route through the input method system. This calls our
        // NSTextInputClient methods (insertText, setMarkedText, etc.)
        // for IME-aware input. For non-IME input, it calls insertText
        // directly with the typed character.
        handleInputMethodEvent(event)
    }

    package override func keyUp(with event: NSEvent) {
        heldReviewKeys.remove(event.keyCode)
        heldTasksKeys.remove(event.keyCode)
        // Key-up uses physical identity, even if modifiers changed while held.
        if event.keyCode == 49 {
            applySpaceLeader(spaceLeader.spaceUp())
        }
    }

    package override func flagsChanged(with event: NSEvent) {
        // Cmd press/release while the pointer is stationary still needs to update
        // the go-to-definition link preview (#2630): pressing Cmd over a symbol
        // should underline it and show the hand cursor, and releasing Cmd should
        // clear both. AppKit delivers a flagsChanged (not a mouseMoved) for this,
        // so re-send a motion at the current pointer to let the BEAM recompute.
        let commandHeld = event.modifierFlags.contains(.command)
        guard commandHeld != lastCommandHeld else { return }
        lastCommandHeld = commandHeld
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        mouseMoved(with: event)
    }


    // MARK: - Space leader helpers

    private func handleSpaceLeaderKeyDown(_ event: NSEvent, modifiers: UInt8, interceptSpace: Bool) -> Bool {
        // A release can arrive after the mode changes. A new literal press supersedes any press that lost its key-up on a focus change.
        let repeatingPress = event.isARepeat && spaceLeader.phase != .idle
        let effect: SpaceLeaderChord.Effect
        if event.keyCode == 49 && (modifiers == 0 || repeatingPress) {
            if interceptSpace || repeatingPress {
                effect = spaceLeader.spaceDown(isRepeat: event.isARepeat)
            } else {
                if !event.isARepeat {
                    applySpaceLeader(spaceLeader.cancel())
                    spaceLeader = SpaceLeaderChord()
                }
                return false
            }
        } else if interceptSpace {
            effect = spaceLeader.keyDown(codepoint: codepoint(from: event, mods: modifiers), modifiers: modifiers)
        } else {
            applySpaceLeader(spaceLeader.cancel())
            return false
        }
        applySpaceLeader(effect)
        return effect != .passThrough
    }

    /// Deferred spaces and text composition from the prior surface must not filter a newly opened offer.
    package func keyboardOwnerDidChange() {
        inlineObjectState.pendingVimDropFocus = false
        applySpaceLeader(spaceLeader.cancel())
        if focusPolicy.focusOwnerState.decodedOwner?.ownsSnapshotDrawer == true {
            clearOptimisticTextInputMode()
        }
        cancelIMECompositionIfTargetChanged()
    }

    /// Physical resolution is sent as an intent; no literal text is emitted before it.
    func applySpaceLeader(_ effect: SpaceLeaderChord.Effect) {
        let gesture: SpaceLeaderGesture
        switch effect {
        case .passThrough, .consumed: return
        case .begin: gesture = .begin
        case .tap: gesture = .tap
        case .repeatInitial: gesture = .repeatInitial
        case .repeatNext: gesture = .repeatNext
        case .chord(let codepoint, let modifiers):
            gesture = .chord(codepoint: codepoint, modifiers: modifiers)
        case .cancel: gesture = .cancel
        }
        if effect != .begin && effect != .cancel { recoveryManager?.onKeySent() }
        encoder.send(.spaceLeaderGesture(gesture))
    }

    /// Extract a codepoint from an event for the chord gui_action.
    /// Tries named keys first, then characters.
    private func codepoint(from event: NSEvent, mods: UInt8) -> UInt32 {
        if let cp = KeyPressIdentity.namedCodepoint(event.keyCode) {
            return cp
        }
        // For printable characters, use the character value
        let chars = event.modifierFlags.contains(.control)
            ? KeyPressIdentity.controlCharacters(from: event) : event.characters
        if let characters = chars, let scalar = characters.unicodeScalars.first {
            return scalar.value
        }
        return 0
    }


    @discardableResult
    private func handleInputMethodEvent(_ event: NSEvent) -> Bool {
        if let inputMethodEventHandlerForTesting {
            return inputMethodEventHandlerForTesting(event)
        }
        if let inputContext {
            return inputContext.handleEvent(event)
        }
        interpretKeyEvents([event])
        return true
    }

    private static func routesToInputMethodDuringComposition(_ event: NSEvent) -> Bool {
        guard !event.modifierFlags.contains(.control),
              !event.modifierFlags.contains(.command) else { return false }

        switch event.keyCode {
        case 36, 48, 51, 53, 76, 115, 116, 117, 119, 121, 123, 124, 125, 126:
            return true
        default:
            return false
        }
    }

    private func handleSubagentPeekActivation(codepoint: UInt32, modifiers: UInt8) -> Bool {
        guard modifiers == 0, codepoint == 9 || codepoint == 13 else { return false }
        let gui = dispatcher.guiState
        let peek = gui.subagentPeekState
        guard let owner = focusPolicy.focusOwnerState.decodedOwner, owner.ownsAgentConversation,
              owner.windowID == UInt32(peek.metadata.parentWindowID), peek.metadata.parentWindowID != 0,
              gui.agentChatState.visible, !gui.agentChatState.promptFocused,
              gui.agentChatState.question?.focused != true,
              !gui.whichKeyState.visible else { return false }
        if codepoint == 9 { return peek.selectNextVisibleStep() }
        guard let token = peek.visibleSelectedStep else { return false }
        let offer = gui.agentChatState.draftAttachmentOffer
        return encoder.send(.subagentPeek(.startedKey, windowID: peek.metadata.parentWindowID, displayed: offer == 0 ? "" : String(offer), target: token, row: 0, column: 0)).wasAccepted
    }

    /// Sends a key owned by the committed picker through the same sequenced path as editor keys.
    package func sendPickerKey(codepoint: UInt32, modifiers: UInt8) {
        guard focusPolicy.focusOwnerState.decodedOwner?.ownsPicker == true else { return }
        sendKeyPress(codepoint: codepoint, modifiers: modifiers)
    }

    /// Sends a key press and updates recovery tracking in one place.
    ///
    /// Stamps a latency correlation sequence (ticket #2215) so the resulting
    /// frame's commit_frame resolves a keystroke-to-present sample on the shared
    /// dispatcher recorder.
    nonisolated static func reviewDecisionIntent(_ characters: String?) -> Wire.TaskReviewIntent? {
        switch characters {
        case "y": .keep
        case "n": .reject
        case "Y": .keepAll
        default: nil
        }
    }

    /// Hit-tests the same native bounds the Review pane is placed in, including the remainder after the fitted grid.
    func reviewPane(at point: NSPoint) -> TaskReviewPane? {
        let gui = dispatcher.guiState
        guard let placement = gui.agentChatState.conversationPaneGeometry else { return nil }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
        return gui.taskReviewPaneState.panes.first { pane in
            pane.frame(in: placement, viewport: bounds.size, displayScale: scale)?.contains(point) ?? false
        }
    }

    var focusedReviewDecisionWindowID: UInt16? {
        let gui = dispatcher.guiState
        guard gui.statusBarState.mode == .normal,
              gui.statusBarState.pendingKeys.isEmpty, !gui.whichKeyState.visible,
              let owner = focusPolicy.focusOwnerState.decodedOwner,
              owner.responderKind == .editorView, owner.surface == 0,
              let windowID = UInt16(exactly: owner.windowID),
              let pane = gui.taskReviewPaneState.panes.first(where: { $0.id == windowID }),
              !pane.document.nodes.values.contains(where: { $0.kind == .emptyAction }) else { return nil }
        return windowID
    }

    func sendKeyPress(codepoint: UInt32, modifiers: UInt8) {
        // Replacing the transport during a nested callback cannot give a held
        // key authority on the replacement connection.
        if let captured = keyCaptureConnectionGeneration, captured != inputConnectionGeneration { return }
        let focusOwner = focusPolicy.focusOwnerState.decodedOwner
        // IME callbacks and delayed character dispatch must never turn a decision
        // into a raw key without the keyDown event's exact painted offer.
        if modifiers & ~0x01 == 0, focusedReviewDecisionWindowID != nil,
           Self.reviewDecisionIntent(UnicodeScalar(codepoint).map { String($0) }) != nil {
            return
        }
        if let origin = tasksKeyOrigin {
            sendTasksKey(codepoint: codepoint, modifiers: modifiers, origin: origin)
            return
        }
        let localEditorKeys = focusOwner?.ownsAgentQueue != true && focusOwner?.ownsActMenu != true
            && focusOwner?.ownsOutputDrawer != true && focusOwner?.ownsTasksDrawer != true
            && focusOwner?.ownsPrompt != true && focusOwner?.ownsSnapshotDrawer != true
        if focusOwner?.ownsPicker == true,
           let preview = dispatcher.guiState.pickerState.previewActivation(codepoint: codepoint, modifiers: modifiers) {
            recoveryManager?.onKeySent()
            encoder.send(FrontendActionComposition.outbound(PickerOverlay.Action.activateItem(
                generation: preview.generation, activationID: preview.activationID
            )))
            return
        }
        if localEditorKeys {
            updateOptimisticTextInputMode(codepoint: codepoint, modifiers: modifiers)
            dispatcher.previewCompletionNavigation(codepoint: codepoint, modifiers: modifiers)
            dispatcher.previewFileTreeNavigation(codepoint: codepoint, modifiers: modifiers)
        }
        recoveryManager?.onKeySent()
        let seq = dispatcher.latency.stamp()
        let peekOwnsKeyboard = focusOwner?.ownsPrompt != true && dispatcher.guiState.subagentPeekState.metadata.pane?.focused == true
        let composerOffer = localEditorKeys && !peekOwnsKeyboard && (codepoint == 13 || codepoint == 102)
            ? dispatcher.guiState.agentChatState.draftAttachmentOffer : 0
#if MINGA_VISIBLE_RESPONSE
        VisibleTrace.record(.key(input: seq))
#endif
        let receipt = encoder.send(.keyPress(codepoint: codepoint, modifiers: modifiers, sequence: seq, composerOffer: composerOffer))
        guard receipt.wasAccepted else { return }
        noteAcceptedKeyForEarlyPresentation(seq)
        if focusOwner?.ownsPicker == true {
            dispatcher.previewPickerNavigation(codepoint: codepoint, modifiers: modifiers, sequence: seq)
        }
    }

    var tasksKeyOrigin: TasksKeyOrigin? {
        // An event with no captured offer must not acquire one while dispatching.
        if let tasksKeyEvent { return tasksKeyEvent.origin }
        return tasksPresentationOrigin()
    }

    func tasksPresentationOrigin(receivedAt: TimeInterval? = nil) -> TasksKeyOrigin? {
        let owner = focusPolicy.focusOwnerState.decodedOwner
        if owner?.ownsPrompt == true { return nil }
        let menu = dispatcher.guiState.actMenuState
        let committedMenu = owner?.ownsActMenu == true && menu.menu?.boundKeys == true ? menu.menu?.offerID : nil
        let paintedMenu = menu.keyboardPresentation.paintedKeyOffer(in: window, receivedAt: receivedAt)
        if let offer = matchingOffer(committedMenu, painted: paintedMenu) {
            let visible = offer != 0 && menu.requestPresentation.paintedKeyOffer(in: window, receivedAt: receivedAt) == offer
            return .menu(offer, targetVisible: visible)
        }
        let drawer = dispatcher.guiState.tasksDrawerState
        let committedDrawer = owner?.ownsTasksDrawer == true ? drawer.drawer.keyOffer : nil
        guard let offer = matchingOffer(committedDrawer, painted: drawer.keyboardPresentation.paintedKeyOffer(in: window)) else {
            return nil
        }
        let visible = offer != 0 && drawer.requestPresentation.paintedKeyOffer(in: window) == offer
        return .drawer(offer, targetVisible: visible)
    }

    private func matchingOffer(_ committed: UInt64?, painted: UInt64?) -> UInt64? {
        // During either half of a transition, keep the origin but no authority.
        committed == painted ? painted : 0
    }

    func sendTasksKey(codepoint: UInt32, modifiers: UInt8, origin: TasksKeyOrigin) {
        recoveryManager?.onKeySent()
        switch origin {
        case .drawer(let offer, let targetVisible):
            encoder.send(.tasksDrawerKey(codepoint: codepoint, modifiers: modifiers, offer: offer,
                                         targetVisible: targetVisible))
        case .menu(let offer, let targetVisible):
            if offer != 0 {
                encoder.send(.actMenuKey(offerID: offer, codepoint: codepoint, modifiers: modifiers,
                                         targetVisible: targetVisible))
            }
        }
    }

    /// Clears stale local text-input prediction when the authoritative BEAM mode changes.
    package func statusBarModeDidChange() {
        if !Self.statusModeUsesLiteralSpace(statusMode: statusBarState?.mode) {
            clearOptimisticTextInputMode()
        }
        consumePendingVimDropFocusIfReady()
    }

    /// Returns whether frontend space-leader interception should stand down.
    /// BEAM state remains authoritative; this adds a short local prediction so text typed immediately after `i` is not misclassified as a normal-mode leader chord before the status bar message catches up.
    private func spaceLeaderShouldTreatSpaceLiterally() -> Bool {
        if Self.statusModeUsesLiteralSpace(statusMode: statusBarState?.mode) { return true }
        if dispatcher.guiState.newProjectModalState.visible { return true }
        if dispatcher.guiState.subagentPeekState.metadata.pane?.editing == true { return true }
        if dispatcher.guiState.agentChatState.question?.focused == true { return true }
        return optimisticTextInputMode
    }

    /// Returns true for BEAM modes where SPC is typed text, not a leader chord.
    /// CUA is encoded as normal mode, so it intentionally stays false here.
    package nonisolated static func statusModeUsesLiteralSpace(statusMode: EditorMode?) -> Bool {
        switch statusMode {
        case .insert, .command, .search, .replace:
            return true
        default:
            return false
        }
    }

    /// Keeps the short-lived text-input prediction in sync with outgoing keys.
    func updateOptimisticTextInputMode(codepoint: UInt32, modifiers: UInt8) {
        if codepoint == 27 {
            clearOptimisticTextInputMode()
            return
        }

        guard modifiers == 0 else { return }
        let statusMode = statusBarState?.mode
        guard !Self.statusModeUsesLiteralSpace(statusMode: statusMode) else { return }
        let cursorShape = dispatcher.committedEditorSnapshot?.metadata.cursorShape ?? .block
        guard Self.shouldOptimisticallyEnterTextInputMode(codepoint: codepoint, statusMode: statusMode, cursorShape: cursorShape) else { return }

        markOptimisticTextInputMode()
    }

    /// Returns true for Vim-normal keys that immediately enter insert-like text input.
    /// The cursor-shape gate avoids applying Vim assumptions while CUA mode is active.
    package nonisolated static func shouldOptimisticallyEnterTextInputMode(codepoint: UInt32, statusMode: EditorMode?, cursorShape: CursorShape) -> Bool {
        guard statusMode == .normal, cursorShape == .block else { return false }

        switch codepoint {
        case 0x69, 0x49, 0x61, 0x41, 0x6F, 0x4F, 0x73, 0x53, 0x43, 0x52:
            return true
        default:
            return false
        }
    }

    /// Starts or refreshes the short optimistic text-input window.
    private func markOptimisticTextInputMode() {
        optimisticTextInputMode = true
        optimisticTextInputModeToken &+= 1
        let token = optimisticTextInputModeToken

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(optimisticTextInputModeTimeoutMs)) { [weak self] in
            guard let self, self.optimisticTextInputModeToken == token else { return }
            self.optimisticTextInputMode = false
        }
    }

    /// Clears the local text-input prediction immediately.
    func clearOptimisticTextInputMode() {
        guard optimisticTextInputMode else { return }
        optimisticTextInputMode = false
        optimisticTextInputModeToken &+= 1
    }

}
