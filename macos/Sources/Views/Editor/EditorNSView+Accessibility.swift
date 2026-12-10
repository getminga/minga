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
    private var labels: [(frame: CGRect, element: EditorFileLabelAccessibilityElement)] = []

    func readFocus() -> EditorPaneAccessibilityElement? {
        // Copy through a local so the result is not a `sending` value.
        var current: EditorPaneAccessibilityElement?
        lock.withLock { _ in current = focused }
        return current
    }

    func writeFocus(_ element: EditorPaneAccessibilityElement?) {
        lock.withLock { _ in focused = element }
    }

    func label(at point: CGPoint) -> EditorFileLabelAccessibilityElement? {
        var result: EditorFileLabelAccessibilityElement?
        lock.withLock { _ in result = labels.first(where: { $0.frame.contains(point) })?.element }
        return result
    }

    func writeLabels(_ labels: [(frame: CGRect, element: EditorFileLabelAccessibilityElement)]) {
        lock.withLock { _ in self.labels = labels }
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
        let panes = accessibilityPaneElements()
        _ = updateAccessibilityFileLabels()
        var children: [Any] = []
        for pane in panes {
            if let label = accessibilityFileLabelCache[pane.identity] { children.append(label) }
            children.append(pane)
        }
        children.append(contentsOf: mingaCursorButtons.values.map { $0 as Any })
        return children
    }

    package nonisolated override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        if let label = accessibilityElementsSnapshot.label(at: point) { return label }
        return super.accessibilityHitTest(point)
    }

    package nonisolated override var accessibilityFocusedUIElement: Any? {
        accessibilityElementsSnapshot.readFocus()
    }

    package override func isAccessibilityElement() -> Bool {
        return true
    }

    package override func isAccessibilityEnabled() -> Bool {
        return true
    }

    var accessibilityHasNativeKeyboardFocus: Bool {
        NSApp.isActive && window?.isKeyWindow == true && window?.firstResponder === self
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

    func updateAccessibilityFileLabels() -> Bool {
        var shown: Set<EditorAccessibilityIdentity> = []
        var hitFrames: [(CGRect, EditorFileLabelAccessibilityElement)] = []
        var changed = false
        if let presentation = editorPresentation {
            for surface in presentation.snapshot.surfaces {
                guard let (label, rect) = visibleFileLabel(for: surface, presentation: presentation) else { continue }
                let identity = fileLabelIdentity(for: surface)
                shown.insert(identity)
                let element: EditorFileLabelAccessibilityElement
                if let existing = accessibilityFileLabelCache[identity] {
                    element = existing
                } else {
                    element = EditorFileLabelAccessibilityElement(parent: self, identity: identity) { [weak self] in
                        guard let self, self.accessibilityFileLabelCache[identity] != nil,
                              let presentation = self.editorPresentation,
                              let pane = presentation.snapshot.surface(for: identity.windowID),
                              self.fileLabelIdentity(for: pane) == identity,
                              self.visibleFileLabel(for: pane, presentation: presentation) != nil else { return }
                        self.requestAccessibilityFocus(for: identity)
                    }
                    accessibilityFileLabelCache[identity] = element
                    changed = true
                }
                let frame = accessibilityScreenRect(for: rect)
                hitFrames.append((frame, element))
                changed = element.update(label: label.identity, frame: frame) || changed
            }
        }
        for identity in accessibilityFileLabelCache.keys where !shown.contains(identity) {
            accessibilityFileLabelCache.removeValue(forKey: identity)?.setAccessibilityEnabled(false)
            changed = true
        }
        accessibilityElementsSnapshot.writeLabels(hitFrames)
        return changed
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
        return snapshot.surfaces
            .filter { presentation.textLayout?.renderedWindowIDs.contains($0.windowId) ?? true }
            .sorted { lhs, rhs in
                let left = lhs.paneGeometry.textRect
                let right = rhs.paneGeometry.textRect
                return (left.row, left.col, lhs.windowId) < (right.row, right.col, rhs.windowId)
            }
            .map { surface in
                EditorAccessibilityProjection.build(
                    surface: surface,
                    connectionID: dispatcher.connectionID,
                    isActivePane: snapshot.activeSurface?.windowId == surface.windowId,
                    localTransform: presentation.localTransform,
                    cellWidth: cellWidth,
                    cellHeight: effectiveCellHeight,
                    promptTransform: surface.windowId == 65534 ? presentation.textLayout?.promptTransform : nil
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
        let focused = accessibilityHasNativeKeyboardFocus
        for element in accessibilityPaneCache.values {
            element.updateNativeKeyboardFocus(focused)
        }
        _ = accessibilityPaneElements()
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
        for label in accessibilityFileLabelCache.values { label.setAccessibilityEnabled(false) }
        accessibilityFileLabelCache.removeAll(keepingCapacity: true)
        accessibilityPaneCache.removeAll(keepingCapacity: true)
        accessibilityProjections.removeAll(keepingCapacity: true)
        accessibilityProjectionKey = nil
        accessibilityElementsSnapshot.writeFocus(nil)
        accessibilityElementsSnapshot.writeLabels([])
        lastAccessibilityIdentities.removeAll(keepingCapacity: true)
        lastAccessibilitySelections.removeAll(keepingCapacity: true)
        lastAccessibilityActiveIdentity = nil
    }

    func publishAccessibilityPresentationChanges() {
        synchronizeAccessibilityPresentation()
        let projections = accessibilityProjections
        let paneElements = accessibilityPaneElements()
        let identities = Set(projections.map(\.identity))
        let labelsChanged = updateAccessibilityFileLabels()
        if identities != lastAccessibilityIdentities || labelsChanged {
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

