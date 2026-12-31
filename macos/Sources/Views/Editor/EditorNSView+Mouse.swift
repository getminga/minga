import MingaUI
import AppKit
import SwiftUI
import os
import Synchronization
import MetalKit
import MingaProtocol

@MainActor
extension EditorNSView {
    /// Shows or hides the pointing-hand cursor for a navigable Cmd+hover symbol
    /// (#2630). Driven by the BEAM's `set_link_cursor` command via the dispatcher.
    /// Uses the same guarded push/pop discipline as the split-divider cursor.
    package func setLinkCursorActive(_ active: Bool) {
        if active {
            guard sentCommandHover else { return }
        }
        guard linkCursorActive != active else { return }
        linkCursorActive = active
        if active {
            NSCursor.pointingHand.push()
        } else {
            NSCursor.pop()
        }
    }

    /// A native surface interrupted editor motion; returning to either route is a new observation.
    func clearMotionHistory() {
        lastTextHover = nil
        lastMoveRow = -1
        lastMoveCol = -1
    }

    func clearCommandHoverOnLeave() {
        guard sentCommandHover || linkCursorActive else { return }
        sentCommandHover = false
        clearMotionHistory()
        // Pop the hand before another native surface takes ownership of the cursor.
        setLinkCursorActive(false)
        retireEarlyKeyOffer()
        encoder.send(.mouse(row: -1, column: -1, button: MOUSE_BUTTON_NONE, modifiers: 0, eventType: MOUSE_MOTION, clickCount: 1))
    }


    /// Buffer input uses only the immutable native layout that reached the display.
    func sendPresentedText(event: NSEvent, button: UInt8, eventType: UInt8, clickCount: UInt8) -> Bool {
        sendPresentedText(at: convert(event.locationInWindow, from: nil), button: button, modifiers: KeyPressIdentity.modifierBits(from: event.modifierFlags), eventType: eventType, clickCount: clickCount)
    }

    func sendPresentedText(at point: CGPoint, button: UInt8, modifiers: UInt8, eventType: UInt8, clickCount: UInt8) -> Bool {
        let capturedWindow = textGestureWindows[button]
        let layout = dispatcher.visibleEditorPresentation?.textLayout
        let commandHover = eventType == MOUSE_MOTION && modifiers & Self.commandHoverModifier != 0
        let hit = layout.flatMap {
            $0.hit(at: point, capturedWindowID: capturedWindow, snapToRow: !commandHover)
                ?? (eventType == MOUSE_PRESS ? presentedTextInsetHit(at: point, layout: $0) : nil)
        }
        if eventType == MOUSE_RELEASE { textGestureWindows.removeValue(forKey: button) }
        guard let hit else {
            if eventType == MOUSE_MOTION {
                lastTextHover = nil
                if layout != nil { clearCommandHoverOnLeave() }
            }
            guard let capturedWindow else {
                return layout?.promptTransform?.clip.contains(point) ?? false
            }
            if eventType == MOUSE_RELEASE {
                let target = EditorTextTarget(windowID: capturedWindow, presentationID: 0, rowIndex: 0, rowID: 0, utf16Offset: 0)
                encoder.send(.editorText(target: target, button: button, modifiers: modifiers, eventType: eventType, clickCount: clickCount, scrollX: 0, scrollY: 0))
            }
            return true
        }
        if eventType == MOUSE_PRESS { textGestureWindows[button] = hit.target.windowID }
        if eventType == MOUSE_MOTION {
            guard lastTextHover != hit.target || lastTextHoverModifiers != modifiers else { return true }
            lastTextHover = hit.target
            lastTextHoverModifiers = modifiers
            sentCommandHover = modifiers & Self.commandHoverModifier != 0
            retireEarlyKeyOffer()
        }
        let row = eventType == MOUSE_MOTION ? Int16(clamping: Int(point.y / effectiveCellHeight)) : 0
        let col = eventType == MOUSE_MOTION ? cellColumn(at: point, row: row) : 0
        encoder.send(.editorText(target: hit.target, button: button, modifiers: modifiers, eventType: eventType, clickCount: clickCount, scrollX: eventType == MOUSE_DRAG ? hit.scrollX : 0, scrollY: eventType == MOUSE_DRAG ? hit.scrollY : 0, anchorRow: UInt16(clamping: row), anchorCol: UInt16(clamping: col)))
        return true
    }

    /// The gap before the glyphs is part of the text, not a raw grid cell.
    /// Clamp to the shown row's first text position within the same pane aperture.
    private func presentedTextInsetHit(at point: CGPoint, layout: PresentedTextLayout) -> PresentedTextLayout.Hit? {
        guard let snapshot = editorPresentationSnapshot, snapshot.drawsGutterMargins,
              dividerHitState(at: point) == .none else { return nil }
        for pane in layout.panes where pane.windowID != 65534 {
            let textLeft = pane.rect.minX
            guard point.x >= textLeft - CoreTextMetalRenderer.gutterRightGapPt, point.x < textLeft,
                  point.y >= pane.rect.minY, point.y < pane.rect.maxY,
                  let surface = snapshot.surface(for: pane.windowID),
                  paneContentFrame(for: surface, snapshot: snapshot).contains(point) else { continue }
            return layout.hit(at: CGPoint(x: textLeft, y: point.y), capturedWindowID: pane.windowID, snapToRow: false)
        }
        return nil
    }

    // MARK: - Mouse

    package override func mouseDown(with event: NSEvent) {
        // Drop pointer input while a live resize is in flight (#2655, AC5): the view
        // geometry is changing and the on-screen content is a crop of the last committed
        // frame, so a hit-test would map against stale, in-flux geometry. Events are
        // discarded, not queued: nothing is replayed after the resize ends. The same
        // guard gates every geometry-hit-testing handler below; press/release pairs
        // that straddle a resize are completed by viewWillStartLiveResize instead.
        guard !inLiveResize else { return }
        retireEarlyKeyOffer()
        if reviewPane(at: convert(event.locationInWindow, from: nil)) != nil,
           dividerHitState(at: convert(event.locationInWindow, from: nil)) == .none {
            consumeLeftGestureTail = true
            return
        }
        // A press acts on the row the frame on screen drew under the pointer, so a fold in motion ends only after the hit tests below.
        defer { endFoldTransition() }
        if event.modifierFlags.intersection([.control, .option, .shift, .command]) == .control {
            controlClickIsSecondary = true
            secondaryMouseDown(with: event, modifiers: KeyPressIdentity.modifierBits(from: event.modifierFlags.subtracting(.control)))
            return
        }
        controlClickIsSecondary = false
        consumeLeftGestureTail = false
        leftMousePressActive = true
        focusPolicy.pointerReturnedToEditor()
        // A capsule's click, remove button and drag are the object's, never a text click (#5297).
        if beginInlineObjectPress(event) { return }

        let point = convert(event.locationInWindow, from: nil)
        let diagnostics = dispatcher.guiState.diagnosticsDrawerState.list
        if diagnostics.focused, diagnostics.offer != 0 {
            consumeLeftGestureTail = true
            encoder.send(.surfaceAction(surface: .structuredList(.diagnostics), offer: diagnostics.offer, actionID: "close", rowID: 0))
            return
        }
        // A focused quickfix drawer closes on a click outside it; once a jump hands the keyboard to the file,
        // clicks in the file only move the cursor and the drawer stays.
        let quickfix = dispatcher.guiState.quickfixDrawerState.list
        if quickfix.focused, quickfix.offer != 0 {
            consumeLeftGestureTail = true
            encoder.send(.surfaceAction(surface: .structuredList(.quickfix), offer: quickfix.offer, actionID: "close", rowID: 0))
            return
        }
        // A focused Show output drawer closes on a click outside it, like Quickfix.
        for drawer in [dispatcher.guiState.installOutputDrawerState, dispatcher.guiState.snapshotDrawerState] {
            let list = drawer.list
            if list.focused, list.offer != 0 {
                consumeLeftGestureTail = true
                encoder.send(.surfaceAction(surface: .structuredList(list.surface), offer: list.offer, actionID: "close", rowID: 0))
                return
            }
        }
        if handleReviewRibbonPress(at: point, secondary: false) {
            consumeLeftGestureTail = true
            return
        }
        if beginScrollIndicatorDrag(at: point) {
            return
        }

        if handleFoldChevronClick(at: point) {
            consumeLeftGestureTail = true
            return
        }

        resetCursorBlink()
        leftMouseDownPoint = point
        leftMouseDragStarted = false
        dividerDragState = dividerHitState(at: point)
        if dividerDragState != .none {
            setDividerCursorState(dividerDragState)
        }
        let (row, col) = dividerDragState == .none ? cellPosition(from: event) : dividerPressCellPosition(at: point, state: dividerDragState)
        let cc = UInt8(clamping: event.clickCount)
        let modifiers = KeyPressIdentity.modifierBits(from: event.modifierFlags)
        if dividerDragState != .none {
            encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_LEFT, modifiers: modifiers, eventType: MOUSE_PRESS, clickCount: cc))
        } else if !sendPresentedText(event: event, button: MOUSE_BUTTON_LEFT, eventType: MOUSE_PRESS, clickCount: cc) {
            switch sendPresentedGutterPress(at: point, button: MOUSE_BUTTON_LEFT, modifiers: modifiers, clickCount: cc) {
            case .sent:
                break
            case .dropped:
                leftMouseDownPoint = nil
                consumeLeftGestureTail = true
            case .noPresentedTarget:
                encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_LEFT, modifiers: modifiers, eventType: MOUSE_PRESS, clickCount: cc))
            }
        }
    }

    package override func mouseUp(with event: NSEvent) {
        retireEarlyKeyOffer()
        if controlClickIsSecondary {
            controlClickIsSecondary = false
            secondaryMouseUp(with: event, modifiers: KeyPressIdentity.modifierBits(from: event.modifierFlags.subtracting(.control)))
            return
        }
        if consumeLeftGestureTail {
            consumeLeftGestureTail = false
            leftMousePressActive = false
            return
        }
        if endInlineObjectPress(event) {
            leftMousePressActive = false
            return
        }
        guard !inLiveResize else { return }
        leftMousePressActive = false
        if isDraggingScrollIndicator {
            isDraggingScrollIndicator = false
            scrollIndicatorDragOffset = nil
            endThumbDragPresentation()
            flashScrollIndicator()
            return
        }

        let point = convert(event.locationInWindow, from: nil)
        let (row, col) = dividerDragState == .none ? cellPosition(from: event) : rawCellPosition(at: point)
        if !(dividerDragState == .none && sendPresentedText(event: event, button: MOUSE_BUTTON_LEFT, eventType: MOUSE_RELEASE, clickCount: 1)) {
            encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_LEFT, modifiers: KeyPressIdentity.modifierBits(from: event.modifierFlags), eventType: MOUSE_RELEASE, clickCount: 1))
        }
        leftMouseDownPoint = nil
        leftMouseDragStarted = false
        if scrollHorizontalWindowId != nil { invalidateLocalPresentation() }
        if dividerDragState != .none {
            dividerDragState = .none
            setDividerCursorState(dividerHitState(at: point))
        }
    }

    package override func rightMouseDown(with event: NSEvent) {
        retireEarlyKeyOffer()
        // Hit-tested against the frame on screen first, as in mouseDown.
        defer { endFoldTransition() }
        secondaryMouseDown(with: event, modifiers: KeyPressIdentity.modifierBits(from: event.modifierFlags))
    }

    package override func rightMouseUp(with event: NSEvent) {
        retireEarlyKeyOffer()
        secondaryMouseUp(with: event, modifiers: KeyPressIdentity.modifierBits(from: event.modifierFlags))
    }

    private func secondaryMouseDown(with event: NSEvent, modifiers: UInt8) {
        if reviewPane(at: convert(event.locationInWindow, from: nil)) != nil {
            consumeRightGestureTail = true
            return
        }
        guard !inLiveResize else { return }
        consumeRightGestureTail = false
        rightMousePressActive = true
        focusPolicy.pointerReturnedToEditor()
        resetCursorBlink()
        let point = convert(event.locationInWindow, from: nil)
        if handleReviewRibbonPress(at: point, secondary: true) {
            consumeRightGestureTail = true
            return
        }
        if inlineObjectSecondaryPress(at: point) {
            consumeRightGestureTail = true
            return
        }
        if let target = foldChevronTarget(at: point) {
            encoder.send(.actMenuTarget(.fold(windowID: target.windowID, generation: target.generation, sourceLine: target.line)))
            consumeRightGestureTail = true
            return
        }
        let clickCount = UInt8(clamping: event.clickCount)
        guard !sendPresentedText(at: point, button: MOUSE_BUTTON_RIGHT, modifiers: modifiers, eventType: MOUSE_PRESS, clickCount: clickCount) else { return }
        switch sendPresentedGutterPress(at: point, button: MOUSE_BUTTON_RIGHT, modifiers: modifiers, clickCount: clickCount) {
        case .sent:
            break
        case .dropped:
            consumeRightGestureTail = true
        case .noPresentedTarget:
            let (row, col) = cellPosition(from: event)
            encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_RIGHT, modifiers: modifiers, eventType: MOUSE_PRESS, clickCount: clickCount))
        }
    }

    private func secondaryMouseUp(with event: NSEvent, modifiers: UInt8) {
        defer {
            rightMousePressActive = false
            consumeRightGestureTail = false
        }
        guard rightMousePressActive, !consumeRightGestureTail else { return }
        let point = convert(event.locationInWindow, from: nil)
        if !sendPresentedText(at: point, button: MOUSE_BUTTON_RIGHT, modifiers: modifiers, eventType: MOUSE_RELEASE, clickCount: 1) {
            let (row, col) = cellPosition(from: event)
            encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_RIGHT, modifiers: modifiers, eventType: MOUSE_RELEASE, clickCount: 1))
        }
    }

    package override func otherMouseDown(with event: NSEvent) {
        retireEarlyKeyOffer()
        if reviewPane(at: convert(event.locationInWindow, from: nil)) != nil {
            consumeMiddleGestureTail = true
            return
        }
        // Dropped during a live resize (see mouseDown). otherMouseUp stays ungated so a
        // press that straddles the resize still delivers its release.
        guard !inLiveResize else { return }
        // Hit-tested against the frame on screen first, as in mouseDown.
        defer { endFoldTransition() }
        consumeMiddleGestureTail = false
        middleMousePressActive = true
        focusPolicy.pointerReturnedToEditor()
        let point = convert(event.locationInWindow, from: nil)
        let (row, col) = cellPosition(from: event)
        let modifiers = KeyPressIdentity.modifierBits(from: event.modifierFlags)
        guard !sendPresentedText(event: event, button: MOUSE_BUTTON_MIDDLE, eventType: MOUSE_PRESS, clickCount: 1) else { return }
        switch sendPresentedGutterPress(at: point, button: MOUSE_BUTTON_MIDDLE, modifiers: modifiers, clickCount: 1) {
        case .sent:
            break
        case .dropped:
            consumeMiddleGestureTail = true
        case .noPresentedTarget:
            encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_MIDDLE, modifiers: modifiers, eventType: MOUSE_PRESS, clickCount: 1))
        }
    }

    package override func otherMouseUp(with event: NSEvent) {
        retireEarlyKeyOffer()
        if consumeMiddleGestureTail {
            consumeMiddleGestureTail = false
            middleMousePressActive = false
            return
        }
        middleMousePressActive = false
        let (row, col) = cellPosition(from: event)
        if !(sendPresentedText(event: event, button: MOUSE_BUTTON_MIDDLE, eventType: MOUSE_RELEASE, clickCount: 1)) {
            encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_MIDDLE, modifiers: KeyPressIdentity.modifierBits(from: event.modifierFlags), eventType: MOUSE_RELEASE, clickCount: 1))
        }
    }

    package override func mouseDragged(with event: NSEvent) {
        guard !consumeLeftGestureTail, !controlClickIsSecondary else { return }
        guard !inLiveResize else { return }
        retireEarlyKeyOffer()
        if continueInlineObjectPress(event) { return }
        if isDraggingScrollIndicator {
            let point = convert(event.locationInWindow, from: nil)
            updateThumbDragPresentation(atY: point.y)
            return
        }

        let point = convert(event.locationInWindow, from: nil)
        if dividerDragState != .none {
            setDividerCursorState(dividerDragState)
        } else if !shouldSendTextDrag(for: event) {
            return
        }
        let (row, col) = dividerDragState == .none ? cellPosition(from: event) : rawCellPosition(at: point)
        if !(dividerDragState == .none && sendPresentedText(event: event, button: MOUSE_BUTTON_LEFT, eventType: MOUSE_DRAG, clickCount: 1)) {
            encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_LEFT, modifiers: KeyPressIdentity.modifierBits(from: event.modifierFlags), eventType: MOUSE_DRAG, clickCount: 1))
        }
    }

    package override func mouseMoved(with event: NSEvent) {
        guard !inLiveResize else { return }
        if dispatcher.guiState.hoverCardState.capturesPointer(at: event.locationInWindow, window: window) {
            // An AppKit tracking area still receives motion under a SwiftUI overlay.
            clearCommandHoverOnLeave()
            clearMotionHistory()
            lastPointerPoint = nil
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        if reviewPane(at: point) != nil {
            clearCommandHoverOnLeave()
            clearPointerChromeState()
            return
        }
        lastPointerPoint = point
        let divider = dividerHitState(at: point)
        let capsule = divider == .none ? editorPresentation?.geometry?.foldCapsuleHit(at: point) : nil
        let objectHover = divider == .none && capsule == nil ? inlineObjectHover(at: point) : nil
        let pointerOnChrome = divider != .none || capsule != nil || objectHover != nil
        if pointerOnChrome { clearCommandHoverOnLeave() }
        // Pop the hand before the divider pushes its cursor; push it only after the divider popped.
        if capsule == nil { setFoldCapsuleHover(nil) }
        if objectHover == nil { setInlineObjectHover(nil) }
        setDividerCursorState(divider)
        if capsule != nil { setFoldCapsuleHover(capsule) }
        if objectHover != nil { setInlineObjectHover(objectHover) }
        updateGutterHover(at: point)
        if pointerOnChrome {
            clearMotionHistory()
            return
        }
        let (row, col) = cellPosition(from: event)
        if sendPresentedText(event: event, button: MOUSE_BUTTON_NONE, eventType: MOUSE_MOTION, clickCount: 1) {
            // A raw cell is a duplicate only within an uninterrupted raw motion route.
            lastMoveRow = -1
            lastMoveCol = -1
            return
        }
        var modifiers = KeyPressIdentity.modifierBits(from: event.modifierFlags)
        if dispatcher.visibleEditorPresentation?.textLayout != nil {
            // The native text hit test missed. A fallback event can still hover chrome, but must not preview a symbol behind it.
            modifiers &= ~Self.commandHoverModifier
        }
        guard row != lastMoveRow || col != lastMoveCol || modifiers != lastMoveModifiers else { return }
        lastMoveRow = row
        lastMoveCol = col
        lastMoveModifiers = modifiers
        sentCommandHover = modifiers & Self.commandHoverModifier != 0
        retireEarlyKeyOffer()
        encoder.send(.mouse(row: row, column: col, button: MOUSE_BUTTON_NONE, modifiers: modifiers, eventType: MOUSE_MOTION, clickCount: 1))
    }

    package override func mouseExited(with event: NSEvent) {
        clearCommandHoverOnLeave()
        clearMotionHistory()
        lastPointerPoint = nil
        if dividerDragState == .none {
            setDividerCursorState(.none)
        }
        clearGutterHover()
        setFoldCapsuleHover(nil)
        setInlineObjectHover(nil)
        if trackpadGesture == nil, scrollTrackpadWindowId == nil, scrollHorizontalWindowId == nil {
            resetSmoothScrollState()
        }
        super.mouseExited(with: event)
    }

    ///
    /// #2661: during an active selection drag, local presentation scrolling
    /// defers to BEAM-authoritative anchors — drag-autoscroll is BEAM-owned,
    /// so new wheel input goes to the BEAM without local prediction. A
    /// precise position already on screen still reconciles its earlier rows.
    var isSelectionDragActive: Bool {
        Self.isSelectionDragActive(
            hasMouseDownPoint: leftMouseDownPoint != nil,
            isDividerDragActive: dividerDragState != .none,
            isDraggingScrollIndicator: isDraggingScrollIndicator
        )
    }

    package nonisolated static func isSelectionDragActive(hasMouseDownPoint: Bool, isDividerDragActive: Bool, isDraggingScrollIndicator: Bool) -> Bool {
        hasMouseDownPoint && !isDividerDragActive && !isDraggingScrollIndicator
    }

    private func shouldSendTextDrag(for event: NSEvent) -> Bool {
        if leftMouseDragStarted {
            return true
        }

        let point = convert(event.locationInWindow, from: nil)
        guard let downPoint = leftMouseDownPoint else {
            leftMouseDownPoint = point
            leftMouseDragStarted = true
            return true
        }

        let dx = point.x - downPoint.x
        let dy = point.y - downPoint.y
        let distance = sqrt(dx * dx + dy * dy)
        guard distance >= textDragThreshold else { return false }

        leftMouseDragStarted = true
        return true
    }

    var dividerHitHalfTolerance: CGFloat {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
        return 2.5 / scale
    }

    func dividerHitState(at point: NSPoint) -> DividerCursorState {
        if let region = dividerHitRegion(at: point) {
            return region.rect.height > region.rect.width ? .vertical : .horizontal
        }

        if verticalSeparatorColFromFrameState(at: point) != nil { return .vertical }
        if horizontalSeparatorRowFromFrameState(at: point) != nil { return .horizontal }
        return .none
    }

    func setDividerCursorState(_ nextState: DividerCursorState) {
        guard dividerCursorState != nextState else { return }
        if dividerCursorState != .none {
            NSCursor.pop()
        }

        switch nextState {
        case .none:
            break
        case .vertical:
            NSCursor.resizeLeftRight.push()
        case .horizontal:
            NSCursor.resizeUpDown.push()
        }

        dividerCursorState = nextState
    }

    private func handleFoldChevronClick(at point: NSPoint) -> Bool {
        guard let target = foldChevronTarget(at: point) else { return false }
        encoder.send(.foldToggleAtLine(windowID: target.windowID, generation: target.generation, bufferLine: target.line))
        return true
    }

    private func foldChevronTarget(at point: NSPoint) -> (windowID: UInt16, generation: UInt64, line: UInt32)? {
        guard let (gutter, entry) = foldChevronEntry(at: point),
              let content = editorPresentationSnapshot?.content(for: gutter.windowId) else { return nil }
        return (gutter.windowId, content.accessibilityGeneration, entry.bufLine)
    }

    private func handleReviewRibbonPress(at point: NSPoint, secondary: Bool) -> Bool {
        guard bounds.contains(point),
              let hit = presentedActMenuGeometry?.ribbonHit(at: point) else { return false }
        switch hit {
        case .head(let action):
            encoder.send(action)
            return true
        case .mark:
            // A body or human/kept mark must not be normalized into a source-text
            // right-click, which the BEAM would otherwise treat as a review target.
            return secondary
        }
    }

    private func foldChevronEntry(at point: NSPoint) -> (gutter: CommittedGutter, entry: Wire.GutterEntry)? {
        guard let (gutter, _, entry) = resolvedGutterHit(at: point) else { return nil }
        guard Int(gutter.signColWidth) >= 3 else { return nil }

        let gutterX = CGFloat(gutter.contentCol) * cellWidth + CoreTextMetalRenderer.gutterLeftMarginPt
        let foldColumnOffset = CGFloat(CoreTextMetalRenderer.foldColumnOffset(gutter))
        let foldStartX = gutterX + foldColumnOffset * cellWidth
        guard point.x >= foldStartX && point.x < foldStartX + cellWidth else { return nil }

        switch entry.displayType {
        case .foldOpen, .foldStart:
            return (gutter, entry)
        case .normal, .foldContinuation, .wrapContinuation, .blank:
            return nil
        }
    }

    private func updateGutterHover(at point: NSPoint) {
        let ribbonTip = editorPresentation?.geometry?.ribbonHeadLabel(at: point)
        if ribbonTip != ribbonHoverToolTip {
            ribbonHoverToolTip = ribbonTip
            toolTip = ribbonTip
        }
        let hit = resolvedGutterHit(at: point)
        let nextInGutter = hit != nil
        let nextWindowId = hit?.gutter.windowId
        let nextRowIndex = hit?.rowIndex

        guard nextInGutter != isMouseInGutter || nextWindowId != gutterHoverWindowId || nextRowIndex != gutterHoverRowIndex else { return }
        isMouseInGutter = nextInGutter
        gutterHoverWindowId = nextWindowId
        gutterHoverRowIndex = nextRowIndex
        invalidateLocalPresentation()
    }

    /// Hovers `capsule`, or no capsule: the next frame tints it and the pointer shows a pointing hand over it.
    func setFoldCapsuleHover(_ capsule: CGRect?, requestDraw: Bool = true) {
        guard capsule != hoveredFoldCapsule else { return }
        hoveredFoldCapsule = capsule
        if (capsule != nil) != foldCapsuleCursorActive {
            foldCapsuleCursorActive = capsule != nil
            if foldCapsuleCursorActive { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        if requestDraw { invalidateLocalPresentation() }
    }

    func clearGutterHover() {
        if ribbonHoverToolTip != nil {
            ribbonHoverToolTip = nil
            toolTip = nil
        }
        guard isMouseInGutter || gutterHoverWindowId != nil || gutterHoverRowIndex != nil else { return }
        isMouseInGutter = false
        gutterHoverWindowId = nil
        gutterHoverRowIndex = nil
        invalidateLocalPresentation()
    }

    private func resolvedGutterHit(at point: NSPoint) -> (gutter: CommittedGutter, rowIndex: Int, entry: Wire.GutterEntry)? {
        guard let (surface, gutter) = gutterHit(at: point) else { return nil }
        if let pane = editorPresentation?.textLayout?.panes.first(where: { $0.windowID == gutter.windowId && $0.foldInMotion }) {
            return foldMotionGutterHit(at: point, pane: pane, surface: surface, gutter: gutter)
        }

        // Clip the physical point first, then invert the displayed vertical transform.
        // Rows just outside the committed viewport may now be visible at either edge.
        var y = point.y
        if let presentation = visibleLocalScrollPresentation, presentation.windowId == gutter.windowId {
            y += presentation.offset.y
        }
        let presentationRow: Int
        if let snapshot = editorPresentationSnapshot {
            let contentMinY = paneContentFrame(for: surface, snapshot: snapshot).minY
            presentationRow = Int(floor((y - contentMinY) / effectiveCellHeight))
        } else {
            presentationRow = Int(floor(y / effectiveCellHeight)) - Int(gutter.contentRow)
        }
        // The row counts visible rows and resolves to its store index, so a row a closed fold hides is never hit.
        guard let hit = surface.content.row(atPresentationRow: presentationRow),
              let entry = gutter.entry(atStoreIndex: hit.storeIndex) else { return nil }
        return (gutter, hit.storeIndex, entry)
    }

    /// The gutter row under `point` while a fold moves its pane: the row the frame on screen drew there, read from that frame's rows, which already carry any local scroll.
    private func foldMotionGutterHit(
        at point: NSPoint, pane: PresentedTextLayout.Pane, surface: PresentedWindowSurface, gutter: CommittedGutter
    ) -> (gutter: CommittedGutter, rowIndex: Int, entry: Wire.GutterEntry)? {
        guard let row = pane.row(atY: point.y), let entry = surface.gutterEntry(atRowIndex: Int(row.rowIndex)) else { return nil }
        return (gutter, Int(row.rowIndex), entry)
    }

    /// Whether the presented row, rather than the committed grid, handles a gutter press.
    enum PresentedGutterPress: Equatable {
        case noPresentedTarget, sent, dropped
    }

    /// A translated gutter can expose a row outside the committed grid. Use the
    /// same row and lease as the text beside it, not a clamped grid coordinate.
    private func sendPresentedGutterPress(at point: NSPoint, button: UInt8, modifiers: UInt8, clickCount: UInt8) -> PresentedGutterPress {
        guard let layout = editorPresentation?.textLayout,
              let (surface, gutter) = gutterHit(at: point),
              let pane = layout.panes.first(where: { $0.windowID == gutter.windowId }),
              pane.foldInMotion || pane.scrollOffset.y != 0 else { return .noPresentedTarget }
        guard point.y >= pane.rect.minY, point.y < pane.rect.maxY,
              let target = layout.rowStartTarget(windowID: gutter.windowId, atY: point.y),
              Self.rowStartPressPlacesCursor(surface.content.row(at: Int(target.rowIndex)).map(RenderRow.init)) else { return .dropped }
        textGestureWindows[button] = target.windowID
        encoder.send(.editorText(target: target, button: button, modifiers: modifiers, eventType: MOUSE_PRESS, clickCount: clickCount, scrollX: 0, scrollY: 0))
        return .sent
    }

    /// Whether this gutter row can route to a source position without activating an object or fold capsule.
    package static func rowStartPressPlacesCursor(_ row: RenderRow?) -> Bool {
        guard let row else { return false }
        switch row.kind {
        case .normal, .wrapContinuation:
            return true
        case .foldStart:
            return (CoreTextMetalRenderer.foldCapsuleSpan(of: row)?.startCol ?? 1) > 0
        case .virtualLine, .block:
            return false
        }
    }

    private func gutterHit(at point: NSPoint) -> (surface: PresentedWindowSurface, gutter: CommittedGutter)? {
        guard point.x >= 0, point.y >= 0 else { return nil }
        let screenRow = Int(point.y / effectiveCellHeight)

        guard let snapshot = editorPresentationSnapshot else { return nil }

        if let geometry = paneGeometryGutterHit(at: point, screenRow: screenRow),
           let surface = snapshot.surface(for: geometry.windowId),
           let gutter = surface.gutter.gutter {
            return (surface, gutter)
        }

        for surface in snapshot.surfaces {
            guard let gutter = surface.gutter.gutter else { continue }
            let contentFrame = paneContentFrame(for: surface, snapshot: snapshot)
            guard point.y >= contentFrame.minY && point.y < contentFrame.maxY else { continue }

            let gutterX = CGFloat(gutter.contentCol) * cellWidth + CoreTextMetalRenderer.gutterLeftMarginPt
            let gutterWidth = CGFloat(gutter.lineNumberWidth) + CGFloat(gutter.signColWidth)
            let gutterEndX = gutterX + gutterWidth * cellWidth
            guard point.x >= gutterX && point.x < gutterEndX else { continue }

            return (surface, gutter)
        }

        return nil
    }

    func cellPosition(from event: NSEvent) -> (row: Int16, col: Int16) {
        clearSmoothScrollStateIfTargetWindowMissing()
        let rawPoint = convert(event.locationInWindow, from: nil)
        let point = presentationNormalizedPoint(rawPoint)
        let row = cellRow(at: point)
        let col = cellColumn(at: point, row: row)
        return (row, col)
    }

    private func cellRow(at point: NSPoint) -> Int16 {
        if let snapshot = editorPresentationSnapshot, effectiveCellHeight > 0 {
            let screenRow = Int(floor(point.y / effectiveCellHeight))
            if let geometry = paneGeometryHit(at: point, screenRow: screenRow),
               let surface = snapshot.surface(for: geometry.windowId),
               surface.content.fileIdentity?.showsLabel == true {
                let contentMinY = paneContentFrame(for: surface, snapshot: snapshot).minY
                let localRow = max(0, Int(floor((point.y - contentMinY) / effectiveCellHeight)))
                return Int16(clamping: Int(geometry.contentRect.row) + localRow)
            }
        }
        return Int16(point.y / effectiveCellHeight)
    }

    func presentationNormalizedPoint(_ point: NSPoint) -> NSPoint {
        let presentation = visibleLocalScrollPresentation
        let rawRow = Int16(point.y / effectiveCellHeight)
        let rawCol = max(0, Int16(point.x / cellWidth))
        let rawPointWindowId = smoothScrollTargetWindowId(row: rawRow, col: rawCol)
        let content = presentation.flatMap { editorPresentationSnapshot?.content(for: $0.windowId) }
        return Self.presentationNormalizedPoint(
            point,
            rawPointWindowId: rawPointWindowId,
            presentation: presentation,
            targetContentRect: content?.paneGeometry?.contentRect,
            scrollLeft: content?.scrollLeft ?? 0,
            cellWidth: cellWidth,
            cellHeight: effectiveCellHeight
        )
    }

    /// Maps a raw pointer point through the exact local transform used to draw its pane.
    package nonisolated static func presentationNormalizedPoint(
        _ point: NSPoint,
        rawPointWindowId: UInt16?,
        presentation: LocalScrollPresentation?,
        targetContentRect: GUICellRect?,
        scrollLeft: UInt16,
        cellWidth: CGFloat,
        cellHeight: CGFloat
    ) -> NSPoint {
        guard let presentation, rawPointWindowId == presentation.windowId else { return point }
        guard hasActivePresentationOffset(scrollPixelOffset: presentation.offset, scrollElasticOffsetY: 0) else { return point }
        let offset = presentationScrollOffset(scrollLeft: scrollLeft, scrollOffset: presentation.offset)
        let normalized = NSPoint(x: point.x + offset.x, y: point.y + offset.y)
        guard let targetContentRect else { return normalized }
        return clampPresentationPoint(normalized, to: targetContentRect, cellWidth: cellWidth, cellHeight: cellHeight)
    }

    package nonisolated static func hasActivePresentationOffset(scrollPixelOffset: CGPoint, scrollElasticOffsetY: CGFloat) -> Bool {
        scrollPixelOffset.x != 0 || scrollPixelOffset.y != 0 || scrollElasticOffsetY != 0
    }

    package nonisolated static func presentationScrollOffset(scrollLeft: UInt16, scrollOffset: CGPoint) -> CGPoint {
        let x = scrollLeft == 0 && scrollOffset.x < 0 ? 0 : scrollOffset.x
        return CGPoint(x: x, y: scrollOffset.y)
    }

    package nonisolated static func clampPresentationPoint(_ point: NSPoint, to rect: GUICellRect, cellWidth: CGFloat, cellHeight: CGFloat) -> NSPoint {
        guard rect.width > 0, rect.height > 0, cellWidth > 0, cellHeight > 0 else { return point }
        let minX = CGFloat(rect.col) * cellWidth
        let maxX = CGFloat(Int(rect.col) + Int(rect.width)) * cellWidth - 0.001
        let minY = CGFloat(rect.row) * cellHeight
        let maxY = CGFloat(Int(rect.row) + Int(rect.height)) * cellHeight - 0.001
        return NSPoint(x: min(max(point.x, minX), maxX), y: min(max(point.y, minY), maxY))
    }

    func rawCellPosition(at point: NSPoint) -> (row: Int16, col: Int16) {
        let row = max(0, Int16(point.y / effectiveCellHeight))
        let col = max(0, Int16(point.x / cellWidth))
        return (row, col)
    }

    private func dividerPressCellPosition(at point: NSPoint, state: DividerCursorState) -> (row: Int16, col: Int16) {
        let raw = rawCellPosition(at: point)

        switch state {
        case .vertical:
            guard let separatorCol = verticalSeparatorCol(at: point) else { return raw }
            return (raw.row, Int16(separatorCol))
        case .horizontal:
            guard let separatorRow = horizontalSeparatorRow(at: point) else { return raw }
            return (Int16(separatorRow), raw.col)
        case .none:
            return raw
        }
    }

    private func verticalSeparatorCol(at point: NSPoint) -> UInt16? {
        if let region = dividerHitRegion(at: point), region.rect.height > region.rect.width {
            return region.rect.col
        }
        return verticalSeparatorColFromFrameState(at: point)
    }

    private func horizontalSeparatorRow(at point: NSPoint) -> UInt16? {
        if let region = dividerHitRegion(at: point), region.rect.width >= region.rect.height {
            return region.rect.row
        }
        return horizontalSeparatorRowFromFrameState(at: point)
    }

    func cellColumn(at point: NSPoint, row: Int16) -> Int16 {
        guard let gutter = gutterForCellPosition(at: point, row: row) else {
            return fallbackCellColumn(at: point)
        }

        let windowLeft = CGFloat(gutter.contentCol) * cellWidth
        let localX = point.x - windowLeft
        let gutterCols = CGFloat(gutter.lineNumberWidth) + CGFloat(gutter.signColWidth)
        guard gutterCols > 0 else {
            return max(0, Int16(point.x / cellWidth))
        }

        let localCol = localCellColumn(at: localX, gutterCols: gutterCols)
        return max(0, Int16(gutter.contentCol) + localCol)
    }

    private func gutterForCellPosition(at point: NSPoint, row: Int16) -> CommittedGutter? {
        guard row >= 0 else { return nil }
        let rowValue = Int(row)
        guard let snapshot = editorPresentationSnapshot else { return nil }
        let gutters = snapshot.windowGutters

        if let geometry = paneGeometryHit(at: point, screenRow: rowValue),
           let gutter = gutters[geometry.windowId] {
            return gutter
        }

        return snapshot.windowIds.compactMap { gutters[$0] }
            .filter { gutter in
                let startRow = Int(gutter.contentRow)
                let endRow = startRow + Int(gutter.contentHeight)
                let startX = CGFloat(gutter.contentCol) * cellWidth
                let endX = startX + CGFloat(CoreTextMetalRenderer.windowWidthCols(gutter: gutter, frameCols: snapshot.frameState.cols)) * cellWidth
                return rowValue >= startRow && rowValue < endRow && point.x >= startX && point.x < endX
            }
            .max { lhs, rhs in lhs.contentCol < rhs.contentCol }
    }

    private func paneGeometryGutterHit(at point: NSPoint, screenRow: Int) -> GUIPaneGeometry? {
        paneGeometries(at: point, screenRow: screenRow)
            .filter { geometry in
                geometry.hitRegions.contains { region in
                    (region.kind == .gutter || region.kind == .foldControl) && pointInCellRect(point, screenRow: screenRow, rect: region.rect)
                }
            }
            .max { lhs, rhs in lhs.gutterRect.col < rhs.gutterRect.col }
    }

    private func paneGeometryHit(at point: NSPoint, screenRow: Int) -> GUIPaneGeometry? {
        paneGeometries(at: point, screenRow: screenRow)
            .max { lhs, rhs in lhs.totalRect.col < rhs.totalRect.col }
    }

    private func paneGeometries(at point: NSPoint, screenRow: Int) -> [GUIPaneGeometry] {
        guard let snapshot = editorPresentationSnapshot else { return [] }
        if let geo = paneGeometryProjection(for: snapshot), bounds.width > 0, bounds.height > 0 {
            let scale = window?.backingScaleFactor ?? 2.0
            let matched = snapshot.surfaces.compactMap { surface -> GUIPaneGeometry? in
                let paneFrame = geo.frame(for: surface.paneGeometry.totalRect, viewport: bounds.size, displayScale: scale)
                return paneFrame.contains(point) ? surface.paneGeometry : nil
            }
            if !matched.isEmpty { return matched }
        }
        let rawCol = Int(point.x / cellWidth)

        return snapshot.surfaces.map(\.paneGeometry).filter { geometry in
            rowColInCellRect(row: screenRow, col: rawCol, rect: geometry.totalRect)
        }
    }

    func clearPointerChromeState() {
        clearMotionHistory()
        setFoldCapsuleHover(nil)
        if dividerDragState == .none { setDividerCursorState(.none) }
        clearGutterHover()
        setLinkCursorActive(false)
    }

    private func mingaCursorKey(for mark: PresentedEditorGeometry.MingaCursor) -> String {
        "\(mark.windowID):\(mark.cursor.target)"
    }

    func updateMingaCursorButtons(_ marks: [PresentedEditorGeometry.MingaCursor], snapshot: CommittedEditorSnapshot) {
        let shown = Set(marks.map(mingaCursorKey(for:)))
        for id in mingaCursorButtons.keys where !shown.contains(id) {
            mingaCursorButtons.removeValue(forKey: id)?.removeFromSuperview()
        }
        // The chip draws Minga's design token role on the editor surface; before a theme arrives, use the system accent.
        let ink = snapshot.themeColors.map { NSColor($0.roleColor(.minga)) } ?? .controlAccentColor
        let label = snapshot.themeColors.map { NSColor($0.roleColor(.surface)) } ?? .textBackgroundColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.alignment = .center
        for mark in marks {
            let key = mingaCursorKey(for: mark)
            let button: NSButton
            if let existing = mingaCursorButtons[key] {
                button = existing
            } else {
                button = NSButton(frame: mark.label)
                button.isBordered = false
                button.refusesFirstResponder = true
                button.wantsLayer = true
                button.layer?.cornerRadius = Radius.sm
                button.lineBreakMode = .byTruncatingTail
                button.target = self
                button.action = #selector(openMingaCursor(_:))
                addSubview(button)
                mingaCursorButtons[key] = button
            }
            button.frame = mark.label
            button.layer?.backgroundColor = ink.cgColor
            let chipText = mark.cursor.label.isEmpty ? "Minga" : mark.cursor.label
            button.attributedTitle = NSAttributedString(string: chipText, attributes: [
                .font: NSFont.systemFont(ofSize: Typography.Step.small.rawValue),
                .foregroundColor: label,
                .paragraphStyle: paragraph
            ])
            button.identifier = NSUserInterfaceItemIdentifier(mark.cursor.target)
            button.toolTip = mark.cursor.title
            button.setAccessibilityLabel("Minga editing: \(mark.cursor.title)")
        }
    }

    @objc private func openMingaCursor(_ sender: NSButton) {
        guard let target = sender.identifier?.rawValue else { return }
        encoder.send(.executeCommand(name: target))
    }

    private func hitRegion(at point: NSPoint, kind: GUIHitRegion.Kind) -> GUIHitRegion? {
        guard let snapshot = editorPresentationSnapshot else { return nil }
        let screenRow = Int(point.y / effectiveCellHeight)
        let rawCol = Int(point.x / cellWidth)

        return snapshot.surfaces
            .map(\.paneGeometry)
            .flatMap(\.hitRegions)
            .filter { region in
                region.kind == kind && rowColInCellRect(row: screenRow, col: rawCol, rect: region.rect)
            }
            .max { lhs, rhs in lhs.rect.col < rhs.rect.col }
    }

    private func dividerHitRegion(at point: NSPoint) -> GUIHitRegion? {
        guard let snapshot = editorPresentationSnapshot else { return nil }
        let screenRow = Int(point.y / effectiveCellHeight)
        let rawCol = Int(point.x / cellWidth)

        return snapshot.surfaces
            .map(\.paneGeometry)
            .flatMap(\.hitRegions)
            .filter { region in
                region.kind == .divider && pointInDividerHitBounds(point, screenRow: screenRow, rawCol: rawCol, region: region)
            }
            .max { lhs, rhs in lhs.rect.col < rhs.rect.col }
    }

    private func pointInDividerHitBounds(_ point: NSPoint, screenRow: Int, rawCol: Int, region: GUIHitRegion) -> Bool {
        if region.rect.height > region.rect.width {
            let startRow = Int(region.rect.row)
            let endRow = startRow + Int(region.rect.height)
            return screenRow >= startRow && screenRow < endRow && pointInDividerLineTolerance(point, region: region)
        }

        let startCol = Int(region.rect.col)
        let endCol = startCol + Int(region.rect.width)
        return rawCol >= startCol && rawCol < endCol && pointInDividerLineTolerance(point, region: region)
    }

    private func pointInDividerLineTolerance(_ point: NSPoint, region: GUIHitRegion) -> Bool {
        if region.rect.height > region.rect.width {
            let lineX = CGFloat(region.rect.col) * cellWidth
            return abs(point.x - lineX) <= dividerHitHalfTolerance
        }

        let lineY = CGFloat(region.rect.row) * effectiveCellHeight + effectiveCellHeight * 0.5
        return abs(point.y - lineY) <= dividerHitHalfTolerance
    }

    private func verticalSeparatorColFromFrameState(at point: NSPoint) -> UInt16? {
        let screenRow = Int(point.y / effectiveCellHeight)
        guard let snapshot = editorPresentationSnapshot else { return nil }
        return snapshot.metadata.verticalSeparators.first { separator in
            let lineX = CGFloat(separator.col) * cellWidth
            return screenRow >= Int(separator.startRow) && screenRow <= Int(separator.endRow) && abs(point.x - lineX) <= dividerHitHalfTolerance
        }?.col
    }

    private func horizontalSeparatorRowFromFrameState(at point: NSPoint) -> UInt16? {
        let rawCol = Int(point.x / cellWidth)
        guard let snapshot = editorPresentationSnapshot else { return nil }
        return snapshot.metadata.horizontalSeparators.first { separator in
            let lineY = CGFloat(separator.row) * effectiveCellHeight + effectiveCellHeight * 0.5
            let startCol = Int(separator.col)
            let endCol = startCol + Int(separator.width)
            return rawCol >= startCol && rawCol < endCol && abs(point.y - lineY) <= dividerHitHalfTolerance
        }?.row
    }

    private func pointInCellRect(_ point: NSPoint, screenRow: Int, rect: GUICellRect) -> Bool {
        let rawCol = Int(point.x / cellWidth)
        return rowColInCellRect(row: screenRow, col: rawCol, rect: rect)
    }

    func rowColInCellRect(row: Int, col: Int, rect: GUICellRect) -> Bool {
        let startRow = Int(rect.row)
        let endRow = startRow + Int(rect.height)
        let startCol = Int(rect.col)
        let endCol = startCol + Int(rect.width)
        return row >= startRow && row < endRow && col >= startCol && col < endCol
    }

    private func fallbackCellColumn(at point: NSPoint) -> Int16 {
        let gutterCols = CGFloat(editorPresentationSnapshot?.gutterCol ?? 0)
        guard gutterCols > 0 else {
            return max(0, Int16(point.x / cellWidth))
        }

        return localCellColumn(at: point.x, gutterCols: gutterCols)
    }

    private func localCellColumn(at localX: CGFloat, gutterCols: CGFloat) -> Int16 {
        let leftMargin = CoreTextMetalRenderer.gutterLeftMarginPt
        let rightGap = CoreTextMetalRenderer.gutterRightGapPt
        let gutterPixelEnd = leftMargin + gutterCols * cellWidth

        if localX < gutterPixelEnd {
            return max(0, Int16((localX - leftMargin) / cellWidth))
        }

        return max(0, Int16((localX - leftMargin - rightGap) / cellWidth))
    }
}
