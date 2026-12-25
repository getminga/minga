import MingaUI
import AppKit
import SwiftUI
import os
import Synchronization
import MetalKit
import MingaProtocol

// MARK: - NSAccessibility (VoiceOver support)

struct AccessibilityProjectionKey: Equatable {
    let connectionID: UInt64
    let generation: UInt32
    let frameSeq: UInt32
    let localTransform: EditorLocalPresentationTransform?
    let promptTransform: AgentPromptPresentationTransform?
    let cellWidth: CGFloat
    let cellHeight: CGFloat
}

/// Bridges the main-actor projections to AppKit's nonisolated AX queries.
final class AccessibilityElementsSnapshot: @unchecked Sendable {
    // @unchecked: NSAccessibilityElement subclasses are not Sendable; the lock guards their references.
    private let lock = Mutex(())
    private var focused: EditorPaneAccessibilityElement?
    private var modalFocus: AnyObject?

    func readFocus() -> EditorPaneAccessibilityElement? {
        // Copy through a local so the result is not a `sending` value.
        var current: EditorPaneAccessibilityElement?
        lock.withLock { _ in current = focused }
        return current
    }

    func writeFocus(_ element: EditorPaneAccessibilityElement?) {
        lock.withLock { _ in focused = element }
    }

    func writeModalFocus(_ element: AnyObject?) {
        lock.withLock { _ in modalFocus = element }
    }

    func readFocusedElement() -> Any? {
        var current: AnyObject?
        lock.withLock { _ in current = modalFocus ?? focused }
        return current
    }
}

extension EditorNSView {
    package override func accessibilityRole() -> NSAccessibility.Role? {
        return .group
    }

    package override func accessibilityRoleDescription() -> String? {
        return "editor panes"
    }

    package override func accessibilityValue() -> Any? {
        return nil
    }

    package override func accessibilityNumberOfCharacters() -> Int {
        return 0
    }

    package override func accessibilityInsertionPointLineNumber() -> Int {
        return NSNotFound
    }

    package override func accessibilitySelectedText() -> String? {
        return nil
    }

    package override func accessibilitySelectedTextRange() -> NSRange {
        return NSRange(location: NSNotFound, length: 0)
    }

    package override func accessibilityChildren() -> [Any]? {
        if dispatcher.guiState.onboardingState.visible {
            return []
        }
        var children: [Any] = accessibilityPaneElements().map { $0 as Any }
        children.append(contentsOf: mingaCursorButtons.values.map { $0 as Any })
        return children
    }

    package nonisolated override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        return super.accessibilityHitTest(point)
    }

    package nonisolated override var accessibilityFocusedUIElement: Any? {
        accessibilityElementsSnapshot.readFocusedElement()
    }

    package override func isAccessibilityElement() -> Bool {
        if dispatcher.guiState.onboardingState.visible {
            return false
        }
        return true
    }

    package override func isAccessibilityEnabled() -> Bool {
        return true
    }

    var accessibilityHasNativeKeyboardFocus: Bool {
        !dispatcher.guiState.onboardingState.visible
            && NSApp.isActive && window?.isKeyWindow == true && window?.firstResponder === self
    }

    func accessibilityProjection(for identity: EditorAccessibilityIdentity) -> EditorAccessibilityProjection? {
        synchronizeAccessibilityPresentation()
        return accessibilityProjections.first { $0.identity == identity }
    }

    package func accessibilityScreenRect(for localRect: CGRect) -> NSRect {
        guard let window else { return localRect }
        return window.convertToScreen(convert(localRect, to: nil))
    }

    func accessibilityLocalPoint(fromScreen point: NSPoint) -> NSPoint {
        guard let window else { return point }
        return convert(window.convertPoint(fromScreen: point), from: nil)
    }

    func requestAccessibilityFocus(for identity: EditorAccessibilityIdentity) {
        guard accessibilityProjection(for: identity) != nil,
              focusPolicy.requestAccessibilityFocus() else { return }
        refreshAccessibilityNativeFocus()
        encoder.send(.focusWindow(windowID: identity.windowID, generation: identity.generation))
    }

    func nativeApplicationFocusDidSettle() {
        refreshAccessibilityNativeFocus()
        guard let focusedPane = accessibilityFocusedUIElement else { return }
        NSAccessibility.post(element: focusedPane, notification: .focusedUIElementChanged)
    }

    private func accessibilityPaneElements() -> [EditorPaneAccessibilityElement] {
        synchronizeAccessibilityPresentation()
        let projections = accessibilityProjections
        let identities = Set(projections.map(\.identity))
        for (identity, element) in accessibilityPaneCache where !identities.contains(identity) {
            element.invalidate()
        }
        accessibilityPaneCache = accessibilityPaneCache.filter { identities.contains($0.key) }
        let paneElements = projections.map { projection in
            if let existing = accessibilityPaneCache[projection.identity] {
                existing.update(projection: projection, owner: self)
                return existing
            }
            let element = EditorPaneAccessibilityElement(owner: self, projection: projection)
            accessibilityPaneCache[projection.identity] = element
            return element
        }
        for element in paneElements {
            element.setInlineObjectChildren(inlineObjectAccessibilityElements(windowID: element.identity.windowID, parent: element))
        }
        updateAccessibilityFocusedElement(paneElements)
        return paneElements
    }

    private func buildAccessibilityProjections() -> [EditorAccessibilityProjection] {
        // Built from the committed snapshot, not the drawn rows: accessibility describes the document, so a fold in motion is already at its final layout here.
        guard let presentation = editorPresentation, cellWidth > 0, effectiveCellHeight > 0 else { return [] }
        let snapshot = presentation.snapshot
        let paneProjection = paneGeometryProjection(for: snapshot)
        let displayScale = window?.backingScaleFactor ?? 2.0
        return snapshot.surfaces
            .filter { presentation.textLayout?.renderedWindowIDs.contains($0.windowId) ?? true }
            .sorted { lhs, rhs in
                let left = lhs.paneGeometry.textRect
                let right = rhs.paneGeometry.textRect
                return (left.row, left.col, lhs.windowId) < (right.row, right.col, rhs.windowId)
            }
            .map { surface in
                let sourceFrameOverride: CGRect?
                if surface.windowId != 65534, let paneProjection, bounds.width > 0, bounds.height > 0 {
                    let geometry = surface.paneGeometry
                    let paneFramePt = paneProjection.frame(for: geometry.totalRect, viewport: bounds.size, displayScale: displayScale)
                    let hasHeader = surface.content.fileIdentity?.showsLabel == true
                    let contentFramePt = paneProjection.splitHeaderFrames(for: paneFramePt, hasHeader: hasHeader).contentFrame
                    let textX = CGFloat(geometry.textRect.col) * cellWidth
                    let textW = max(0, paneFramePt.maxX - textX)
                    sourceFrameOverride = CGRect(
                        x: textX,
                        y: contentFramePt.minY,
                        width: min(CGFloat(geometry.textRect.width) * cellWidth, textW),
                        height: min(CGFloat(geometry.viewport.rows) * effectiveCellHeight, contentFramePt.height)
                    )
                } else {
                    sourceFrameOverride = nil
                }

                return EditorAccessibilityProjection.build(
                    surface: surface,
                    connectionID: dispatcher.connectionID,
                    isActivePane: snapshot.activeSurface?.windowId == surface.windowId,
                    localTransform: presentation.localTransform,
                    cellWidth: cellWidth,
                    cellHeight: effectiveCellHeight,
                    promptTransform: surface.windowId == 65534 ? presentation.textLayout?.promptTransform : nil,
                    sourceFrameOverride: sourceFrameOverride,
                    presentedRows: surface.windowId == 65534 ? presentation.textLayout?.panes.first(where: { $0.windowID == 65534 })?.rows : nil
                )
            }
    }

    func synchronizeAccessibilityPresentation() {
        guard let presentation = editorPresentation else {
            accessibilityProjectionKey = nil
            accessibilityProjections = []
            return
        }
        let snapshot = presentation.snapshot
        let key = AccessibilityProjectionKey(
            connectionID: dispatcher.connectionID,
            generation: snapshot.generation,
            frameSeq: snapshot.frameSeq,
            localTransform: presentation.localTransform,
            promptTransform: presentation.textLayout?.promptTransform,
            cellWidth: cellWidth,
            cellHeight: effectiveCellHeight
        )
        guard key != accessibilityProjectionKey else { return }
        accessibilityProjectionKey = key
        accessibilityProjections = buildAccessibilityProjections()
    }

    func refreshAccessibilityNativeFocus() {
        if dispatcher.guiState.onboardingState.visible {
            clearAccessibilityNativeFocus()
            return
        }
        let focused = accessibilityHasNativeKeyboardFocus
        for element in accessibilityPaneCache.values {
            element.updateNativeKeyboardFocus(focused)
        }
        _ = accessibilityPaneElements()
    }

    package func enterModalAccessibility(target: AnyObject?) {
        clearAccessibilityNativeFocus()
        accessibilityElementsSnapshot.writeModalFocus(target)
        if let target {
            NSAccessibility.post(element: target, notification: .focusedUIElementChanged)
        }
    }

    package func exitModalAccessibility() {
        accessibilityElementsSnapshot.writeModalFocus(nil)
        refreshAccessibilityNativeFocus()
        let restored: Any = accessibilityElementsSnapshot.readFocus() ?? self
        NSAccessibility.post(element: restored, notification: .focusedUIElementChanged)
    }

    func clearAccessibilityNativeFocus() {
        for element in accessibilityPaneCache.values {
            element.updateNativeKeyboardFocus(false)
        }
        accessibilityElementsSnapshot.writeFocus(nil)
    }

    private func updateAccessibilityFocusedElement(_ paneElements: [EditorPaneAccessibilityElement]) {
        guard accessibilityHasNativeKeyboardFocus,
              let activeIdentity = accessibilityProjections.first(where: \.isActivePane)?.identity
        else {
            accessibilityElementsSnapshot.writeFocus(nil)
            return
        }
        accessibilityElementsSnapshot.writeFocus(
            paneElements.first(where: { $0.identity == activeIdentity })
        )
    }

    func invalidateAccessibilityConnection() {
        for button in mingaCursorButtons.values { button.removeFromSuperview() }
        mingaCursorButtons.removeAll()
        for element in accessibilityPaneCache.values {
            element.invalidate()
        }
        accessibilityPaneCache.removeAll(keepingCapacity: true)
        accessibilityProjections.removeAll(keepingCapacity: true)
        accessibilityProjectionKey = nil
        accessibilityElementsSnapshot.writeFocus(nil)
        lastAccessibilityIdentities.removeAll(keepingCapacity: true)
        lastAccessibilitySelections.removeAll(keepingCapacity: true)
        lastAccessibilityActiveIdentity = nil
    }

    func publishAccessibilityPresentationChanges() {
        synchronizeAccessibilityPresentation()
        let projections = accessibilityProjections
        let paneElements = accessibilityPaneElements()
        let identities = Set(projections.map(\.identity))
        if identities != lastAccessibilityIdentities {
            lastAccessibilityIdentities = identities
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }

        let selections = Dictionary(uniqueKeysWithValues: projections.map { projection in
            let ranges = projection.selectedRanges.isEmpty ? projection.insertionRange.map { [$0] } ?? [] : projection.selectedRanges
            return (projection.identity, ranges.map(NSStringFromRange).joined(separator: ","))
        })
        for projection in projections where selections[projection.identity] != lastAccessibilitySelections[projection.identity] {
            if let element = paneElements.first(where: { $0.identity == projection.identity }) {
                NSAccessibility.post(element: element, notification: .selectedTextChanged)
            }
        }
        lastAccessibilitySelections = selections

        let activeIdentity = projections.first(where: \.isActivePane)?.identity
        if activeIdentity != lastAccessibilityActiveIdentity {
            lastAccessibilityActiveIdentity = activeIdentity
            if let focusedPane = accessibilityFocusedUIElement {
                NSAccessibility.post(element: focusedPane, notification: .focusedUIElementChanged)
            }
        }
    }
}

