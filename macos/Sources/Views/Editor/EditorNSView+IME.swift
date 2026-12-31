import MingaUI
import AppKit
import SwiftUI
import os
import Synchronization
import MetalKit
import MingaProtocol

@MainActor
extension EditorNSView {
    /// Composed text keeps its original destination across the BEAM focus boundary.
    private func commitIMEText(_ text: String, target: IMECommitTarget?, wasComposing: Bool) {
        if let target, target.connectionGeneration != inputConnectionGeneration { return }
        if let origin = target?.tasksKeyOrigin {
            var scalars = text.unicodeScalars.makeIterator()
            if !wasComposing, let scalar = scalars.next(), scalars.next() == nil {
                sendTasksKey(codepoint: scalar.value, modifiers: 0, origin: origin)
            } else if case .menu(let offer, _) = origin, offer != 0, !text.isEmpty {
                recoveryManager?.onKeySent()
                encoder.send(.actMenuFilterText(offerID: offer, text: text))
            }
            return
        }
        if target?.actMenuOfferID != nil {
            for scalar in text.unicodeScalars { sendKeyPress(codepoint: scalar.value, modifiers: 0) }
            return
        }
        if let token = target?.peekComposerToken, let window = target?.peekWindowID {
            encoder.send(.subagentPeek(.insertText, windowID: window, displayed: token, target: text, row: 0, column: 0))
            return
        }
        // AppKit also calls insertText for ordinary keys. The BEAM must interpret those in key order, not as edits to the last rendered draft.
        if wasComposing, let presentation = target?.parentComposerPresentation {
            encoder.send(.subagentPeek(.insertText, windowID: 65_534, displayed: String(presentation), target: text, row: 0, column: 0))
            return
        }
        // An IME commit is one text action, not a burst of keyboard edits. Only
        // the BEAM knows whether its current CUA document owns a selection.
        // Keep specialized native picker/composer/review key routes intact.
        let documentOwner = target?.focusOwner?.surface == 0
            && target?.minibufferMode == nil
            && target?.parentComposerPresentation == nil && focusedReviewDecisionWindowID == nil
        let owner: IMEComposition.CommitOwner = documentOwner
            ? .document(windowID: target?.windowID, presentationID: target?.documentPresentation)
            : (target?.focusOwner == nil ? .unknown : .other)
        switch IMEComposition.commitDisposition(text, wasComposing: wasComposing, owner: owner) {
        case .document(let windowID, let presentationID):
            recoveryManager?.onKeySent()
            encoder.send(.textCommit(text, origin: .document(windowID: windowID, presentationID: presentationID)))
        case .ordered:
            recoveryManager?.onKeySent()
            encoder.send(.textCommit(text, origin: .ordered))
        case .keys:
            for scalar in text.unicodeScalars { sendKeyPress(codepoint: scalar.value, modifiers: 0) }
        case .discard:
            break
        }
    }

    private var currentIMECommitTarget: IMECommitTarget {
        let surface = dispatcher.committedEditorSnapshot?.activeSurface
        let focusOwner = focusPolicy.focusOwnerState.decodedOwner
        // A committed prompt owner (such as New Project) takes input ahead of retained
        // per-pane composer, peek, question, or minibuffer state.
        let promptOwnsText = focusOwner?.ownsPrompt == true
        // Vim search and command entry keep the editor responder. Their visible
        // minibuffer owns composed keys, not the document behind the prompt.
        let minibuffer = dispatcher.guiState.minibufferState
        let minibufferMode = minibuffer.visible ? minibuffer.mode : nil
        let peek = promptOwnsText ? nil : dispatcher.guiState.subagentPeekState.metadata.pane.flatMap {
            $0.focused && $0.editing ? $0 : nil
        }
        let chat = dispatcher.guiState.agentChatState
        let parentComposerOwnsText = !promptOwnsText && chat.visible && chat.promptFocused && chat.promptPresentation != 0
        let question = !promptOwnsText && chat.visible && chat.question?.focused == true ? chat.question : nil
        let documentPresentation = surface.flatMap { surface -> UInt64? in
            guard focusOwner?.surface == 0, minibufferMode == nil, !parentComposerOwnsText, peek == nil,
                  focusOwner?.windowID == UInt32(surface.windowId),
                  let displayed = editorPresentationSnapshot,
                  displayed.content(for: surface.windowId)?.contentEpoch == surface.content.contentEpoch else { return nil }
            return displayed.metadata.textPresentations[surface.windowId]
        }
        let actMenuOfferID = focusOwner?.ownsActMenu == true
            ? dispatcher.guiState.actMenuState.menu?.offerID : nil
        return IMECommitTarget(
            connectionGeneration: inputConnectionGeneration,
            windowID: surface?.windowId,
            contentEpoch: surface?.content.contentEpoch,
            focusOwner: focusOwner,
            minibufferMode: minibufferMode,
            minibufferGeneration: minibuffer.visible ? minibuffer.generation : nil,
            documentPresentation: documentPresentation,
            peekWindowID: peek?.windowID,
            peekComposerToken: peek?.token,
            parentComposerPresentation: parentComposerOwnsText ? chat.promptPresentation : nil,
            questionOffer: question?.offer,
            questionStep: question?.step,
            questionEditing: question?.editing == true,
            actMenuOfferID: actMenuOfferID,
            tasksKeyOrigin: tasksKeyOrigin
        )
    }

    var imeCommitTargetIsCurrent: Bool {
        imeCommitTarget == currentIMECommitTarget
    }

    /// Only present marked text on the Metal caret that owns the composition.
    /// Other responders (including the editor-routed minibuffer) must not paint it in the file.
    var markedEditorText: MarkedEditorText? {
        guard let text = imeComposition.markedText, let target = imeCommitTarget,
              imeCommitTargetIsCurrent else { return nil }
        let windowID: UInt16
        if target.parentComposerPresentation != nil {
            windowID = 65_534
        } else {
            guard target.focusOwner?.surface == 0, target.minibufferMode == nil,
                  target.peekWindowID == nil, target.questionOffer == nil,
                  focusedReviewDecisionWindowID == nil, let documentWindowID = target.windowID,
                  target.focusOwner?.windowID == UInt32(documentWindowID) else { return nil }
            windowID = documentWindowID
        }
        return MarkedEditorText(windowID: windowID, text: text, selectedRange: imeComposition.selectedRange)
    }

    func cancelIMECompositionIfTargetChanged() {
        guard imeComposition.hasMarkedText, !imeCommitTargetIsCurrent else { return }
        cancelIMEComposition()
    }

    func cancelIMEComposition() {
        let hadMarkedText = imeComposition.hasMarkedText
        imeComposition.clear()
        imeCommitTarget = nil
        focusPolicy.nativeTextEditingDidEnd()
        textInputCallbacksSuppressed = true
        if hadMarkedText {
            inputContext?.discardMarkedText()
            invalidateLocalPresentation()
        }
    }

}

// MARK: - NSTextInputClient (IME support)

@MainActor
extension EditorNSView: @MainActor NSTextInputClient {
    /// Called when the input method commits text (final result of composition).
    package func insertText(_ string: Any, replacementRange: NSRange) {
        let handoff = keyDeliveryHandoff
        handoff?.beginKeyCapture()
        defer { handoff?.endKeyCapture() }
        let text: String
        if let attrStr = string as? NSAttributedString {
            text = attrStr.string
        } else if let str = string as? String {
            text = str
        } else {
            return
        }

        let wasComposing = imeComposition.hasMarkedText
        let targetIsCurrent = !wasComposing || imeCommitTargetIsCurrent
        let target = wasComposing ? imeCommitTarget : currentIMECommitTarget
        imeComposition.clear()
        imeCommitTarget = nil
        focusPolicy.nativeTextEditingDidEnd()
        // Only marked text changes locally. Clear it even if the commit is rejected.
        if wasComposing {
            invalidateLocalPresentation()
            if !targetIsCurrent { textInputCallbacksSuppressed = true }
        }

        // Send committed text to the BEAM.
        guard !textInputCallbacksSuppressed, targetIsCurrent, !text.isEmpty else { return }
        commitIMEText(text, target: target, wasComposing: wasComposing)
    }

    /// Called during IME composition to show intermediate text.
    package func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text: String
        if let attrStr = string as? NSAttributedString {
            text = attrStr.string
        } else if let str = string as? String {
            text = str
        } else {
            return
        }

        guard !textInputCallbacksSuppressed else { return }
        if !imeComposition.hasMarkedText {
            imeCommitTarget = currentIMECommitTarget
        }
        guard imeCommitTargetIsCurrent else {
            cancelIMEComposition()
            return
        }
        let previous = imeComposition
        imeComposition.setMarked(text: text, selectedRange: selectedRange,
                                 replacementRange: replacementRange)
        if !imeComposition.hasMarkedText { imeCommitTarget = nil }
        if previous != imeComposition { invalidateLocalPresentation() }
    }

    /// Called to finalize/clear the composition.
    package func unmarkText() {
        let handoff = keyDeliveryHandoff
        handoff?.beginKeyCapture()
        defer { handoff?.endKeyCapture() }
        let hadMarkedText = imeComposition.hasMarkedText
        let targetIsCurrent = imeCommitTargetIsCurrent
        if !textInputCallbacksSuppressed, targetIsCurrent,
           let text = imeComposition.unmark()
        {
            commitIMEText(text, target: imeCommitTarget, wasComposing: true)
        } else {
            imeComposition.clear()
            if !targetIsCurrent { textInputCallbacksSuppressed = true }
        }
        imeCommitTarget = nil
        focusPolicy.nativeTextEditingDidEnd()
        if hadMarkedText { invalidateLocalPresentation() }
    }

    /// Returns the range of the current composition text.
    package func markedRange() -> NSRange {
        return imeComposition.markedRange
    }

    /// Returns the range of the current selection (cursor position as zero-length range).
    package func selectedRange() -> NSRange {
        return NSRange(location: accessibilityCursorOffset(), length: 0)
    }

    package func hasMarkedText() -> Bool {
        return imeComposition.hasMarkedText
    }

    /// Returns the screen rect for the given character range.
    /// Used by the IME to position the candidate window.
    package func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range

        let localRect = visibleCursorRect()

        // Convert to screen coordinates.
        guard let window else { return localRect }
        let windowRect = convert(localRect, to: nil)
        return window.convertToScreen(windowRect)
    }

    /// Returns the character index closest to a screen point.
    package func characterIndex(for point: NSPoint) -> Int {
        guard let window else { return 0 }
        let windowPoint = window.convertPoint(fromScreen: point)
        let localPoint = convert(windowPoint, from: nil)
        if editorPresentation?.textLayout?.renderedWindowIDs.isEmpty == true { return 0 }
        synchronizeAccessibilityPresentation()
        if let hit = editorPresentation?.textLayout?.hit(at: localPoint),
           let projection = accessibilityProjections.first(where: { $0.identity.windowID == hit.target.windowID }),
           let row = projection.rows.first(where: { $0.absoluteRow == Int(hit.target.rowIndex) }) {
            return row.insertionRange(atSourceUTF16Offset: Int(hit.target.utf16Offset))?.location ?? 0
        }
        let point = presentationNormalizedPoint(localPoint)
        let row = max(0, Int(point.y / effectiveCellHeight))
        let col = max(0, Int(cellColumn(at: point, row: Int16(clamping: row))))
        return row * Int(editorPresentationSnapshot?.frameState.cols ?? 0) + col
    }

    /// Returns the attributed substring for the given range.
    /// Used by the IME to inspect surrounding text context.
    package func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        // We don't have a local text model. Return nil gracefully.
        actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
        return nil
    }

    /// Attributes that can be applied to marked text.
    package func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        return [.underlineStyle, .underlineColor]
    }

    private func visibleCursorRect() -> NSRect {
        guard let snapshot = editorPresentationSnapshot, let surface = snapshot.activeSurface else {
            return NSRect(x: 0, y: 0, width: cellWidth, height: effectiveCellHeight)
        }
        let content = surface.content
        if let layout = editorPresentation?.textLayout, !layout.renderedWindowIDs.contains(surface.windowId) {
            return .zero
        }
        if let cursor = content.accessibilityCursor,
           let layout = editorPresentation?.textLayout,
           let pane = layout.panes.first(where: { $0.windowID == surface.windowId }),
           let point = layout.cursor(windowID: surface.windowId, row: cursor.row, utf16: cursor.utf16) {
            return CGRect(x: point.x - pane.scrollOffset.x, y: point.y - pane.scrollOffset.y, width: cellWidth, height: effectiveCellHeight)
                .intersection(pane.rect)
        }
        let scrollLeft = CGFloat(content.scrollLeft) * cellWidth
        let localOffset = visibleLocalScrollPresentation?.windowId == surface.windowId ? visibleLocalScrollPresentation?.offset ?? .zero : .zero
        let cursorCol = surface.residentSemantics.map { UInt32($0.cursor.col) } ?? UInt32(content.cursorCol)
        // A resident cursor names a store index; its screen row counts visible rows from the viewport's first rank.
        let cursorRow = surface.residentSemantics.map { semantics in
            let rank = content.hiddenRows.visibleRank(ofStoreIndex: Int(semantics.cursor.row))
                ?? content.hiddenRows.visibleRank(ofStoreIndex: content.hiddenRows.lastVisibleStoreIndex(atOrBefore: Int(semantics.cursor.row))) ?? 0
            return UInt32(clamping: rank - surface.visibleRanks.lowerBound)
        } ?? UInt32(content.cursorRow)
        let contentFrame = paneContentFrame(for: surface, snapshot: snapshot)
        let x = CGFloat(surface.paneGeometry.textRect.col) * cellWidth + CGFloat(cursorCol) * cellWidth - scrollLeft - localOffset.x
        let y = contentFrame.minY + CGFloat(cursorRow) * effectiveCellHeight - localOffset.y
        return NSRect(x: x, y: y, width: cellWidth, height: effectiveCellHeight)
    }

    private func accessibilityCursorOffset() -> Int {
        synchronizeAccessibilityPresentation()
        return accessibilityProjections.first(where: \.isActivePane)?.insertionRange?.location ?? 0
    }
}
