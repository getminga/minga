import MingaUI
import AppKit
import SwiftUI
import os
import Synchronization
import MetalKit
import MingaProtocol
import MingaRustCore

@MainActor
extension EditorNSView {
    func prepareLocalScrollPresentationForDraw(
        committedSnapshot: CommittedEditorSnapshot, now: CFTimeInterval = CACurrentMediaTime()
    ) -> (LocalScrollPresentation?, needsNextStep: Bool) {
        clearSmoothScrollStateIfTargetWindowMissing(in: committedSnapshot)
        let scrolling = advancePresentationScrollAnimation(snapshot: committedSnapshot, now: now)
        advanceThumbDragPresentation(committedSnapshot: committedSnapshot)
        return (localScrollPresentation, scrolling)
    }

    /// Starts, continues or ends the fold transition against the snapshot this draw renders, and returns the frame to draw.
    ///
    /// A window's newly committed content is compared with the content it drew last. Newer content for the animating window ends the transition at its final state, and may start the next one.

    func scrollTrackTarget(atY y: CGFloat, metrics: EditorScrollTrack.Metrics, content: CommittedWindow, trackFrame: CGRect) -> UInt32 {
        let localY = y - trackFrame.minY
        let position = if let scrollIndicatorDragOffset {
            EditorScrollTrack.target(
                forDraggedY: localY, dragOffset: scrollIndicatorDragOffset, viewHeight: trackFrame.height, metrics: metrics
            )
        } else {
            EditorScrollTrack.target(forY: localY, viewHeight: trackFrame.height, metrics: metrics)
        }
        // A scroll by line can only commit the first rank of a group, so aim the local offset there.
        guard metrics.coordinate == .residentRow,
              let target = content.residentLineScrollTarget(nearRank: Int(position)) else { return position }
        return UInt32(target.rank)
    }

    func scrollTrackFrame(for surface: PresentedWindowSurface, snapshot: CommittedEditorSnapshot) -> CGRect {
        guard surface.content.fileIdentity?.showsLabel == true else { return bounds }
        return paneContentFrame(for: surface, snapshot: snapshot)
    }

    func scrollTrackMetrics(for surface: PresentedWindowSurface) -> EditorScrollTrack.Metrics? {
        EditorScrollTrack.metrics(
            surface: surface, localTransform: visibleLocalScrollPresentation, rowPitch: effectiveCellHeight
        )
    }

    // MARK: - Scrollbar thumb-drag local presentation (#2665)

    /// Captures the active track and sends the first target immediately. Resident panes
    /// also present locally; windowed panes keep the scroll-to-line round trip.
    func beginScrollIndicatorDrag(at point: NSPoint) -> Bool {
        guard let snapshot = editorPresentationSnapshot,
              let surface = snapshot.activeSurface,
              let metrics = scrollTrackMetrics(for: surface),
              EditorScrollTrack.isInTrack(x: point.x, viewWidth: bounds.width),
              EditorScrollTrack.shouldCaptureTrackClick(
                  metrics: metrics, scrollIndicatorAlpha: coreTextRenderer.scrollIndicatorAlpha,
                  alwaysShowScrollbar: alwaysShowScrollbar
              ) else { return false }
        let trackFrame = scrollTrackFrame(for: surface, snapshot: snapshot)
        guard point.y >= trackFrame.minY, point.y <= trackFrame.maxY else { return false }

        let visualBasis: ThumbDragSession.Committed?
        switch metrics.coordinate {
        case .visualRank:
            guard snapshot.metadata.textPresentations[surface.windowId] != nil,
                  let committed = Self.committedThumbDrag(content: surface.content, coordinate: .visualRank)
            else { return false }
            visualBasis = committed
        case .logicalLine, .residentRow:
            visualBasis = nil
        }
        scrollIndicatorDragOffset = EditorScrollTrack.thumb(viewHeight: trackFrame.height, metrics: metrics).flatMap {
            EditorScrollTrack.dragOffset(forY: point.y - trackFrame.minY, thumb: $0)
        }
        let target = scrollTrackTarget(atY: point.y, metrics: metrics, content: surface.content, trackFrame: trackFrame)
        isDraggingScrollIndicator = true

        // Thumb interaction supersedes trackpad/discrete prediction, including reconciliation.
        resetSmoothScrollState()
        cancelThumbDragWatch()
        thumbDragSession = nil
        let windowID = surface.windowId
        scrollIndicatorTarget = ScrollIndicatorTarget(
            windowID: windowID, generation: surface.content.accessibilityGeneration, visualBasis: visualBasis
        )
        if metrics.presentsLocally {
            var session = ThumbDragSession(windowId: windowID, targetLine: target)
            if let intent = session.takeIntent() { sendScrollIndicatorIntent(intent) }
            thumbDragSession = session
            applyThumbDragOffset(target: target, windowId: windowID)
            invalidateLocalPresentation()
            armThumbDragWatch()
        } else {
            sendScrollIndicatorIntent(target)
        }
        flashScrollIndicator()
        return true
    }

    /// Updates the drag target. Resident panes present same-frame and defer the intent to the
    /// per-frame throttle; windowed panes keep sending on every event (today's behavior).
    func updateThumbDragPresentation(atY y: CGFloat) {
        guard let target = scrollIndicatorTarget,
              let snapshot = editorPresentationSnapshot,
              let surface = scrollIndicatorSurface(for: target, in: snapshot),
              let metrics = scrollTrackMetrics(for: surface) else {
            discardCapturedScrollIndicator()
            return
        }
        let trackFrame = scrollTrackFrame(for: surface, snapshot: snapshot)
        let position = scrollTrackTarget(atY: y, metrics: metrics, content: surface.content, trackFrame: trackFrame)
        if let session = thumbDragSession {
            guard position != session.targetLine else { return }
            thumbDragSession?.updateTarget(position)
            applyThumbDragOffset(target: position, windowId: session.windowId)
            invalidateLocalPresentation()
        } else {
            sendScrollIndicatorIntent(position)
        }
    }

    /// Flushes the last target, then follows echo commits without moving the visible rows.
    func endThumbDragPresentation() {
        guard var session = thumbDragSession, session.phase == .dragging else {
            scrollIndicatorTarget = nil
            return
        }
        // Release is in the displayed coordinate space. An authoritative commit that landed
        // before mouseUp but has not drawn must still interrupt the reconcile.
        let intent = session.release(committed: committedThumbDrag(for: session.windowId), now: thumbDragNow())
        thumbDragSession = session
        if let intent { sendScrollIndicatorIntent(intent) }
        if let snapshot = dispatcher.committedEditorSnapshot { reconcileThumbDragOutsideDraw(snapshot) }
    }

    /// Forced discard of an in-flight thumb drag that never silently drops the dragged position:
    /// flushes the final target intent, drops the session (the rest of the gesture, if the button is
    /// still held, degrades to the round-trip path), and zeroes the offset. Used by mid-hold reset
    /// paths that must discard local presentation (Reduce Motion toggle, window resign-key).
    func cancelThumbDragWithFlush() {
        guard var session = thumbDragSession else { return }
        if let intent = session.cancelWithFlush() { sendScrollIndicatorIntent(intent) }
        // Only a held pointer still needs a route for subsequent drag events.
        if !isDraggingScrollIndicator { scrollIndicatorTarget = nil }
        discardThumbDragPresentation()
    }

    /// The old drag and release still belong to the scrollbar, never to editor text.
    /// A fresh mouseDown clears the tail marker and starts a new route.
    private func retireHeldScrollIndicatorPress() {
        guard isDraggingScrollIndicator else { return }
        isDraggingScrollIndicator = false
        scrollIndicatorDragOffset = nil
        leftMousePressActive = false
        consumeLeftGestureTail = true
    }

    private func discardCapturedScrollIndicator(requestDraw: Bool = true) {
        retireHeldScrollIndicatorPress()
        scrollIndicatorTarget = nil
        discardThumbDragPresentation(requestDraw: requestDraw)
    }

    private func discardThumbDragPresentation(requestDraw: Bool = true) {
        guard thumbDragSession != nil else { return }
        cancelThumbDragWatch()
        thumbDragSession = nil
        scrollPixelOffset = CGPoint(x: scrollPixelOffset.x, y: 0)
        if requestDraw { invalidateLocalPresentation() }
    }

    /// Shifts resident rows from the committed top to the dragged line or visual rank.
    private func applyThumbDragOffset(target: UInt32, windowId: UInt16) {
        guard let top = committedThumbDrag(for: windowId)?.anchorTop, effectiveCellHeight > 0 else { return }
        scrollPixelOffset = CGPoint(
            x: scrollPixelOffset.x,
            y: Self.thumbDragPresentationOffsetY(targetLine: target, committedAnchorTop: top, cellHeight: effectiveCellHeight)
        )
    }

    /// The committed scroll presentation of the thumb-drag pane, or nil when it is gone.
    private func committedThumbDrag(for windowId: UInt16) -> ThumbDragSession.Committed? {
        committedThumbDrag(for: windowId, in: editorPresentationSnapshot)
    }

    private func committedThumbDrag(for windowId: UInt16, in snapshot: CommittedEditorSnapshot?) -> ThumbDragSession.Committed? {
        guard let content = snapshot?.content(for: windowId) else { return nil }
        if let target = scrollIndicatorTarget, let basis = target.visualBasis {
            guard content.accessibilityGeneration == target.generation,
                  let committed = Self.committedThumbDrag(content: content, coordinate: .visualRank),
                  committed.hasSameAuthority(as: basis) else { return nil }
            return committed
        }
        return Self.committedThumbDrag(content: content, coordinate: content.rowStoreMode == .resident ? .residentRow : .logicalLine)
    }

    private static func committedThumbDrag(content: CommittedWindow, coordinate: EditorScrollTrack.Coordinate) -> ThumbDragSession.Committed? {
        guard let sp = content.scrollPresentation else { return nil }
        let top: UInt32
        switch coordinate {
        case .visualRank:
            guard let rank = content.wrappedResidentAnchor else { return nil }
            top = UInt32(rank)
        case .residentRow:
            guard content.rowStoreMode == .resident, let rank = content.residentAnchorRank else { return nil }
            top = UInt32(rank)
        case .logicalLine:
            guard !sp.isWrapped else { return nil }
            top = sp.anchorTop
        }
        return ThumbDragSession.Committed(
            anchorTop: top, scrollSeq: sp.scrollSeq, contentEpoch: sp.contentEpoch, layoutGeneration: sp.layoutGeneration
        )
    }

    /// A draw consumes the latest committed anchor and at most one pending target. Unchanged
    /// offsets need no extra frame: the pointer and subsequent commits already request draws.
    private func advanceThumbDragPresentation(committedSnapshot: CommittedEditorSnapshot) {
        guard var session = thumbDragSession else { return }
        let committed = committedThumbDrag(for: session.windowId, in: committedSnapshot)
        let outcome = session.advance(committed: committed, now: thumbDragNow())

        if let intent = outcome.intent, committed != nil { sendScrollIndicatorIntent(intent) }
        if outcome.finished {
            discardCapturedScrollIndicator(requestDraw: false)
        } else {
            thumbDragSession = session
            let rowPitch = cellHeight * CGFloat(committedSnapshot.frameState.lineSpacing)
            if rowPitch > 0 {
                scrollPixelOffset = CGPoint(x: scrollPixelOffset.x, y: CGFloat(outcome.offsetLines) * rowPitch)
            }
            armThumbDragWatch()
        }
    }

    /// Detect a lost mouseUp independently of the GPU, then wake only at the reconcile deadline.
    func armThumbDragWatch() {
        guard thumbDragWatchTask == nil, thumbDragSession != nil else { return }
        let clock = thumbDragClock
        thumbDragWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled, let delay = self?.thumbDragWatchDelay {
                do { try await clock.sleep(for: delay) } catch { return }
                guard !Task.isCancelled else { return }
                self?.checkThumbDragWatch()
            }
        }
    }

    private var thumbDragWatchDelay: Duration? {
        guard let session = thumbDragSession else { return nil }
        return session.phase == .dragging ? .milliseconds(50) : .seconds(max(0, session.watchdogExpiresAt - thumbDragNow()))
    }

    func cancelThumbDragWatch() {
        thumbDragWatchTask?.cancel()
        thumbDragWatchTask = nil
    }

    private func checkThumbDragWatch() {
        guard let session = thumbDragSession else { return }
        switch session.phase {
        case .dragging:
            guard !thumbDragButtonIsHeld() else { return }
            retireHeldScrollIndicatorPress()
            endThumbDragPresentation()
        case .reconciling:
            if let snapshot = dispatcher.committedEditorSnapshot { reconcileThumbDragOutsideDraw(snapshot) }
        }
    }

    private func reconcileThumbDragOutsideDraw(_ snapshot: CommittedEditorSnapshot) {
        let previous = localScrollPresentation
        advanceThumbDragPresentation(committedSnapshot: snapshot)
        if localScrollPresentation != previous { invalidateLocalPresentation() }
    }

    func scrollIndicatorSurface(for target: ScrollIndicatorTarget, in snapshot: CommittedEditorSnapshot) -> PresentedWindowSurface? {
        guard let surface = snapshot.surface(for: target.windowID),
              surface.content.accessibilityGeneration == target.generation else { return nil }
        // Never reinterpret a captured pointer after its coordinate space changes.
        if let basis = target.visualBasis {
            guard let visual = Self.committedThumbDrag(content: surface.content, coordinate: .visualRank),
                  visual.hasSameAuthority(as: basis) else { return nil }
        } else if surface.content.scrollPresentation?.isWrapped == true {
            return nil
        }
        return surface
    }

    private func sendScrollIndicatorIntent(_ position: UInt32) {
        guard let target = scrollIndicatorTarget,
              let snapshot = editorPresentationSnapshot,
              let surface = scrollIndicatorSurface(for: target, in: snapshot) else { return }
        retireEarlyKeyOffer()
        if target.visualBasis != nil {
            guard let presentationID = snapshot.metadata.textPresentations[target.windowID] else { return }
            encoder.send(.scrollToVisualRank(windowID: target.windowID, presentationID: presentationID, rank: position))
        } else {
            // A resident-row position is a rank. The BEAM scrolls this buffer by the line of the row there.
            let line = scrollTrackMetrics(for: surface)?.coordinate == .residentRow
                ? surface.content.residentLineScrollTarget(nearRank: Int(position))?.line ?? position
                : position
            encoder.send(.scrollToLine(windowID: target.windowID, generation: target.generation, line: line))
        }
    }

    /// Pixel offset that shifts resident rows so `targetLine` renders at the viewport top, given
    /// the BEAM's committed `anchorTop`. Positive shifts content up (scrolled toward the end),
    /// matching `scrollPixelOffset.y`. Pure for testability.
    package nonisolated static func thumbDragPresentationOffsetY(targetLine: UInt32, committedAnchorTop: UInt32, cellHeight: CGFloat) -> CGFloat {
        CGFloat(Int64(targetLine) - Int64(committedAnchorTop)) * cellHeight
    }


    /// Shows the scroll indicator and starts a fade timer.
    /// Called on scroll events and when viewport position changes.
    package func flashScrollIndicator(requestDraw: Bool = true) {
        setScrollIndicatorAlpha(1, requestDraw: requestDraw)

        // Cancel any pending fade (both the idle delay and any in-progress steps).
        scrollFadeTask?.cancel()
        scrollFadeTask = nil

        // Don't fade if system preference is "Always show".
        guard !alwaysShowScrollbar else { return }

        let clock = scrollFadeClock
        scrollFadeTask = Task { [weak self, clock] in
            // Initial delay before fade begins.
            do {
                try await clock.sleep(for: .milliseconds(1500))
            } catch {
                return  // Cancelled during idle delay.
            }

            // 6 fade steps, 50ms apart, total 300ms. The view is borrowed only for
            // each synchronous step, never across a sleep, so a released view is freed.
            for step in stride(from: 5, through: 0, by: -1) {
                guard !Task.isCancelled, self?.applyScrollFadeStep(step) == true, step > 0 else { return }
                do {
                    try await clock.sleep(for: .milliseconds(50))
                } catch {
                    return  // Cancelled during fade step.
                }
            }
        }
    }

    /// Applies one fade step. Returns false when the fade must stop because the
    /// scroller became always visible, which restores full opacity instead.
    private func applyScrollFadeStep(_ step: Int) -> Bool {
        if alwaysShowScrollbar {
            setScrollIndicatorAlpha(1)
            return false
        }
        setScrollIndicatorAlpha(Float(step) / 6)
        return true
    }

    private func setScrollIndicatorAlpha(_ alpha: Float, requestDraw: Bool = true) {
        guard coreTextRenderer.scrollIndicatorAlpha != alpha else { return }
        coreTextRenderer.scrollIndicatorAlpha = alpha
        if requestDraw { invalidateLocalPresentation() }
    }

    /// Call once during setup to observe the system scroller style preference.
    func observeScrollerStyle() {
        guard scrollerStyleTask == nil else { return }
        alwaysShowScrollbar = NSScroller.preferredScrollerStyle == .legacy
        if alwaysShowScrollbar {
            coreTextRenderer.scrollIndicatorAlpha = 1.0
        }

        scrollerStyleTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: NSScroller.preferredScrollerStyleDidChangeNotification) {
                guard let self else { return }
                self.scrollerStyleDidChange(alwaysShowsScrollbar: NSScroller.preferredScrollerStyle == .legacy)
            }
        }
    }

    /// Applies a system scroller style change. Always-visible scrollers stop any
    /// fade at full opacity; overlay scrollers flash and fade again.
    package func scrollerStyleDidChange(alwaysShowsScrollbar: Bool) {
        alwaysShowScrollbar = alwaysShowsScrollbar
        if alwaysShowsScrollbar {
            scrollFadeTask?.cancel()
            scrollFadeTask = nil
            setScrollIndicatorAlpha(1)
        } else {
            flashScrollIndicator()
        }
    }

    package override func scrollWheel(with event: NSEvent) {
        dismissInlineObjectPreview()
        // Dropped during a live resize like the left-mouse family (see mouseDown): a wheel
        // event mid-resize would hit-test in-flux geometry and re-establish the scroll
        // offset the resize discard just cleared.
        guard !inLiveResize else { return }
        if event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 { retireEarlyKeyOffer() }
        // A native Review pane never establishes an editor-cell scroll transform.
        if let review = reviewPane(at: convert(event.locationInWindow, from: nil)) {
            let delta = event.hasPreciseScrollingDeltas ? -event.scrollingDeltaY / TaskReviewFit.rowPitch : -event.scrollingDeltaY
            let rows = Int16(clamping: Int(delta.rounded(.towardZero)))
            if rows != 0 {
                let targetContent = dispatcher.committedEditorSnapshot?.content(for: review.id)
                let scroll = targetContent?.scrollPresentation
                verticalScrollSequence = verticalScrollSequence == UInt32.max ? 1 : verticalScrollSequence + 1
                encoder.send(.scrollBatch(
                    windowID: review.id,
                    flags: 0,
                    deltaLines: rows,
                    direction: rows > 0 ? 0 : 1,
                    seq: verticalScrollSequence,
                    anchorLine: 0,
                    anchorOffset: 0,
                    bufferSequence: scroll?.bufferSequence ?? 0,
                    authoritativeScrollSeq: scroll?.authoritativeScrollSeq ?? 0,
                    foldGeneration: scroll?.foldGeneration ?? 0,
                    contentEpoch: scroll?.contentEpoch ?? targetContent?.contentEpoch ?? 0
                ))
            }
            return
        }
        let startsGesture = event.hasPreciseScrollingDeltas && startsTrackpadGesture(event)
        let continuesPaneGesture = event.hasPreciseScrollingDeltas && !startsGesture && trackpadGesture?.windowId != nil
        endFoldTransition()
        if !continuesPaneGesture, sendAgentPromptScroll(event) {
            if startsGesture, trackpadGesture != nil { resetSmoothScrollState() }
            return
        }
        // A resident thumb drag owns scroll presentation while the button is held: ignore concurrent
        // wheel input so the two do not fight over the offset. A post-release reconcile (button up)
        // is superseded by a fresh wheel gesture, so flush-and-drop it and let the wheel take over.
        if let session = thumbDragSession {
            if session.ownsScrollInput { return }
            cancelThumbDragWithFlush()
        }

        let (row, col) = cellPosition(from: event)
        let mods = KeyPressIdentity.modifierBits(from: event.modifierFlags)

        // Flash the scroll indicator on any scroll activity.
        flashScrollIndicator()

        let prior = localScrollPresentation
        if event.hasPreciseScrollingDeltas {
            handleTrackpadScroll(event: event, startsGesture: startsGesture, row: row, col: col, mods: mods)
        } else {
            handleDiscreteScroll(event: event, row: row, col: col, mods: mods)
        }
        if localScrollPresentation != prior || scrollSettleAnimator.isActive ||
            scrollElasticAnimator.isActive || scrollHorizontalAnimator.isActive {
            invalidateLocalPresentation()
        }
    }
    /// Wheel input targets the same displayed TextPresentation as pointer input.
    private func sendAgentPromptScroll(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        guard let pane = editorPresentation?.textLayout?.panes.first(where: {
            $0.windowID == 65534 && $0.rect.contains(point)
        }) else { return false }
        if event.phase == .began { promptScrollAccumulator.reset() }
        let delta: Int32
        if event.hasPreciseScrollingDeltas {
            let events = promptScrollAccumulator.accumulateVertical(deltaY: event.scrollingDeltaY, cellHeight: effectiveCellHeight)
            delta = events.reduce(0) { $0 + ($1 == .scrollDown ? 1 : -1) }
        } else {
            delta = Int32(clamping: Int((-event.scrollingDeltaY).rounded(.awayFromZero)))
        }
        if delta != 0 {
            encoder.send(.agentPromptScroll(windowID: pane.windowID, generation: pane.presentationID, deltaRows: delta))
        }
        return true
    }


    /// Smooth trackpad scrolling: accumulate pixel deltas, emit discrete
    /// events at cell boundaries, and render the fractional offset via Metal.
    /// True while the user is actively dragging a text selection (left mouse
    /// button held down, excluding pane-divider and scrollbar-thumb drags,
    /// which are unrelated gestures that also hold the button down).

#if DEBUG
    package func scrollTrackTargetForTesting(y: CGFloat) -> UInt32 {
        guard let snapshot = editorPresentationSnapshot,
              let surface = snapshot.activeSurface,
              let metrics = scrollTrackMetrics(for: surface) else { return 0 }
        let trackFrame = scrollTrackFrame(for: surface, snapshot: snapshot)
        return scrollTrackTarget(atY: y, metrics: metrics, content: surface.content, trackFrame: trackFrame)
    }

    package struct ScrollDrawSnapshot {
        package let presentation: LocalScrollPresentation?
        package let unconfirmedLines: Int
        package let lastConfirmedAnchorTop: UInt32?
        package let cellHeight: CGFloat
        package let isAnimating: Bool
    }

    package func seedTrackpadReconciliationForTesting(windowId: UInt16, unconfirmedLines: Int, confirmedAnchorTop: UInt32, settling: Bool) {
        scrollTargetWindowId = settling ? nil : windowId
        scrollSettleWindowId = settling ? windowId : nil
        let content = dispatcher.committedEditorSnapshot?.content(for: windowId)
        verticalScrollSequence = verticalScrollSequence == UInt32.max ? 1 : verticalScrollSequence + 1
        let targetLine: UInt32
        let targetOffset: UInt16
        let targetRowID: UInt64
        let isResident = content?.rowStoreMode.isResident == true
        if isResident, let content, let anchorRank = content.residentAnchorRank,
           let resolved = content.scrollTarget(atVisibleRank: max(0, anchorRank + unconfirmedLines)) {
            targetLine = resolved.line
            targetOffset = resolved.offset
            targetRowID = resolved.rowID
        } else {
            targetLine = UInt32(max(0, Int(confirmedAnchorTop) + unconfirmedLines))
            targetOffset = 0
            targetRowID = 0
        }
        pendingVerticalScrolls[windowId] = PendingVerticalScroll(
            seq: verticalScrollSequence,
            anchorLine: targetLine,
            anchorOffset: targetOffset,
            anchorRowID: targetRowID,
            bufferSequence: content?.scrollPresentation?.bufferSequence ?? 0,
            authoritativeScrollSeq: content?.scrollPresentation?.authoritativeScrollSeq ?? 0,
            foldGeneration: content?.scrollPresentation?.foldGeneration ?? 0,
            contentEpoch: content?.scrollPresentation?.contentEpoch ?? content?.contentEpoch ?? 0,
            windowedFallbackBatches: (!isResident && unconfirmedLines != 0)
                ? [(seq: verticalScrollSequence, deltaRows: unconfirmedLines)]
                : []
        )
        scrollPixelOffset = CGPoint(x: 0, y: CGFloat(unconfirmedLines) * effectiveCellHeight)
        if settling {
            scrollSettleAnimator.start(offset: 0, duration: 60)
        }
    }

    package func seedThumbDragReconciliationForTesting(windowId: UInt16, targetLine: UInt32, committedAnchorTop: UInt32) {
        var session = ThumbDragSession(windowId: windowId, targetLine: targetLine)
        _ = session.takeIntent()
        _ = session.release(
            committed: ThumbDragSession.Committed(anchorTop: committedAnchorTop, scrollSeq: 0, contentEpoch: 1, layoutGeneration: 1),
            now: CACurrentMediaTime()
        )
        thumbDragSession = session
        scrollPixelOffset = CGPoint(
            x: 0,
            y: Self.thumbDragPresentationOffsetY(targetLine: targetLine, committedAnchorTop: committedAnchorTop, cellHeight: effectiveCellHeight)
        )
    }

    package func prepareLocalScrollPresentationForTesting(
        committedSnapshot: CommittedEditorSnapshot, now: CFTimeInterval = CACurrentMediaTime()
    ) -> ScrollDrawSnapshot {
        let (presentation, needsNextStep) = prepareLocalScrollPresentationForDraw(committedSnapshot: committedSnapshot, now: now)
        let activeWindowId = presentation?.windowId ?? pendingVerticalScrolls.keys.first
        let content = activeWindowId.flatMap { committedSnapshot.content(for: $0) }
        let unconfirmed = activeWindowId.map { pendingVerticalLineOffset(for: $0, in: content) } ?? 0
        let anchorTop = content?.wrappedResidentAnchor.map { UInt32($0) } ?? content?.scrollPresentation?.anchorTop
        return ScrollDrawSnapshot(
            presentation: presentation,
            unconfirmedLines: unconfirmed,
            lastConfirmedAnchorTop: anchorTop,
            cellHeight: effectiveCellHeight,
            isAnimating: needsNextStep
        )
    }
#endif

    private func startsTrackpadGesture(_ event: NSEvent) -> Bool {
        event.phase == .began || (event.phase == [] && event.momentumPhase == []
            && (trackpadGesture == nil || trackpadGesture?.fingersLifted == true))
    }

    private func handleTrackpadScroll(event: NSEvent, startsGesture: Bool, row: Int16, col: Int16, mods: UInt8) {
        guard event.phase != .mayBegin else { return }
        if startsGesture {
            let target = smoothScrollTargetWindowId(row: row, col: col)
            trackpadGesture = TrackpadGesture(windowId: target)
            scrollTargetWindowId = target
            if target != scrollTrackpadWindowId || target == nil {
                discardTrackpadVerticalRemainder()
            }
            scrollAccumulator.snapHorizontal()
            cancelScrollAnimations()
            let content = target.flatMap { dispatcher.committedEditorSnapshot?.content(for: $0) }
            if let target {
                if let content { reconcilePendingVerticalScroll(against: content) }
                projectTrackpadOffset(windowId: target, content: content)
            } else {
                scrollPixelOffset.y = 0
            }
            if target == scrollHorizontalWindowId {
                scrollHorizontalAnimator.cancel()
            } else {
                resetHorizontalScrollPresentation()
            }
        }
        guard var gesture = trackpadGesture else { return } // Ignore a discarded gesture's tail.

        if event.phase == .changed || event.momentumPhase == .began || event.momentumPhase == .changed {
            scrollTargetWindowId = gesture.windowId
            if gesture.fingersLifted, event.momentumPhase == .began || event.momentumPhase == .changed {
                gesture.fingersLifted = false
                if scrollElasticAnimator.isActive {
                    scrollElasticAnimator.cancel()
                    let limit = effectiveCellHeight * Self.scrollElasticLimitCells
                    scrollElasticRawDistance = PresentationScrollAnimator.inverseRubberBandDistance(
                        offset: abs(scrollElasticOffsetY), limit: limit
                    ) * (scrollElasticOffsetY < 0 ? -1 : 1)
                }
                scrollHorizontalAnimator.cancel()
            }
        }
        let delta = gesture.lockDeltas(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
        let targetContent = gesture.windowId.flatMap { dispatcher.committedEditorSnapshot?.content(for: $0) }
        switch gesture.axis {
        case .horizontal:
            if let targetContent, let scroll = targetContent.scrollPresentation,
               scroll.canPanHorizontally, !scroll.isWrapped {
                applyHorizontalWheelDelta(delta.x, content: targetContent, scroll: scroll)
            } else {
                scrollTargetWindowId = nil
                if gesture.windowId == nil {
                    let columns = scrollAccumulator.accumulateHorizontal(deltaX: delta.x, cellWidth: cellWidth)
                    let button = columns > 0 ? MOUSE_SCROLL_RIGHT : MOUSE_SCROLL_LEFT
                    for _ in 0..<abs(Int(columns)) {
                        sendWheelMouse(button, row: row, col: col, mods: mods)
                    }
                }
            }
        case .vertical:
            applyVerticalTrackpadDelta(delta.y, row: row, col: col, mods: mods, targetContent: targetContent)
        case .undecided:
            break
        }

        if event.phase == .ended || event.phase == .cancelled
            || event.momentumPhase == .ended || event.momentumPhase == .cancelled {
            if gesture.axis == .horizontal {
                finishHorizontalTrackpadGesture(windowId: gesture.windowId)
                scrollTargetWindowId = nil
            } else {
                finishSmoothScrollGesture()
            }
        }
        if event.phase == .ended {
            gesture.fingersLifted = true
        }
        trackpadGesture = event.phase == .cancelled || event.momentumPhase == .ended || event.momentumPhase == .cancelled
            ? nil : gesture
    }

    private func applyHorizontalWheelDelta(_ deltaX: CGFloat, content: CommittedWindow, scroll: GUIScrollPresentation) {
        if scrollHorizontalWindowId != content.windowId {
            resetHorizontalScrollPresentation()
            scrollHorizontalWindowId = content.windowId
        }
        acknowledgeHorizontalPan(in: content.windowId, ack: scroll.horizontalPanAck)
        let left = pendingHorizontalPans[content.windowId]?.left ?? Int(content.scrollLeft)
        let right = max(Int(scroll.horizontalPanLimit) - left, 0)
        let columns = scrollAccumulator.accumulateHorizontal(
            deltaX: deltaX, cellWidth: cellWidth, left: left, right: right
        )
        if columns != 0 {
            if horizontalPanSequence < UInt32.max,
               encoder.send(.horizontalPan(windowID: content.windowId, deltaColumns: columns, inputSeq: horizontalPanSequence + 1)).wasAccepted {
                horizontalPanSequence += 1
                pendingHorizontalPans[content.windowId] = HorizontalScrollPrediction(
                    left: left + Int(columns), inputSeq: horizontalPanSequence
                )
            } else {
                scrollAccumulator.snapHorizontal()
            }
        }
        scrollPixelOffset.x = horizontalPanOffset(for: content, residual: scrollAccumulator.pixelOffsetX)
    }

    private func finishHorizontalTrackpadGesture(windowId: UInt16?) {
        guard let windowId, windowId == scrollHorizontalWindowId else { return }
        let residual = scrollAccumulator.pixelOffsetX
        scrollHorizontalAnimator.start(offset: residual, duration: scrollAnimateEnabled ? Self.horizontalScrollSettleDuration : 0)
        if !scrollHorizontalAnimator.isActive {
            scrollPixelOffset.x -= residual
        }
    }

    private func resetHorizontalScrollPresentation() {
        scrollHorizontalWindowId = nil
        scrollAccumulator.snapHorizontal()
        scrollHorizontalAnimator.cancel()
        scrollPixelOffset.x = 0
    }

    private func acknowledgeHorizontalPan(in windowId: UInt16, ack: UInt32) {
        horizontalPanSequence = max(horizontalPanSequence, ack)
        if let pending = pendingHorizontalPans[windowId], ack >= pending.inputSeq {
            pendingHorizontalPans.removeValue(forKey: windowId)
        }
    }

    private func horizontalPanOffset(for content: CommittedWindow, residual: CGFloat) -> CGFloat {
        let columns = pendingHorizontalPans[content.windowId]?.columns(from: content.scrollLeft) ?? 0
        return CGFloat(columns) * cellWidth + residual
    }

    private func reconcilePendingHorizontalPans(in snapshot: CommittedEditorSnapshot) {
        var retired: [UInt16] = []
        for (windowId, pending) in pendingHorizontalPans {
            guard let scroll = snapshot.content(for: windowId)?.scrollPresentation,
                  scroll.canPanHorizontally, !scroll.isWrapped else {
                retired.append(windowId)
                continue
            }
            horizontalPanSequence = max(horizontalPanSequence, scroll.horizontalPanAck)
            if scroll.horizontalPanAck >= pending.inputSeq { retired.append(windowId) }
        }
        for windowId in retired {
            pendingHorizontalPans.removeValue(forKey: windowId)
        }
    }

    private func applyVerticalTrackpadDelta(_ deltaY: CGFloat, row: Int16, col: Int16, mods: UInt8, targetContent: CommittedWindow?) {
        guard deltaY != 0 else { return }
        if let targetContent { reconcilePendingVerticalScroll(against: targetContent) }
        let selecting = isSelectionDragActive
        if selecting {
            holdTrackpadRestDuringSelection()
        } else if let remainder = trackpadRemainderDuringSelection {
            scrollAccumulator.pixelOffsetY = remainder
            trackpadRemainderDuringSelection = nil
        }
        if let targetContent, scrollTargetWindowId == targetContent.windowId,
           let anchor = targetContent.residentAnchorRank, let maxTop = targetContent.residentMaxTop,
           selecting || hiddenTrackpadRows[targetContent.windowId] != nil {
            applyTrackpadDeltaWithHiddenRows(deltaY, content: targetContent, anchor: anchor, maxTop: maxTop, selecting: selecting)
            return
        }
        var pendingLines = selecting ? 0 : scrollTargetWindowId.map { pendingVerticalLineOffset(for: $0, in: targetContent) } ?? 0
        let previousY = CGFloat(pendingLines) * effectiveCellHeight + scrollAccumulator.pixelOffsetY
        let events = scrollAccumulator.accumulateVertical(deltaY: deltaY, cellHeight: effectiveCellHeight)
        if let windowId = scrollTargetWindowId {
            let wireDelta = Int16(clamping: events.reduce(0) { $0 + ($1 == .scrollDown ? 1 : -1) })
            if wireDelta != 0 {
                sendAnchoredVerticalScrollIntent(
                    windowId: windowId,
                    wireDelta: wireDelta,
                    in: targetContent,
                    suppressLocalPrediction: selecting
                )
                if !selecting {
                    pendingLines = pendingVerticalLineOffset(for: windowId, in: targetContent)
                }
            }
        } else {
            for event in events {
                let button = event == .scrollDown ? MOUSE_SCROLL_DOWN : MOUSE_SCROLL_UP
                sendWheelMouse(button, row: row, col: col, mods: mods)
            }
        }
        if selecting {
            clearElasticScroll()
            return
        }
        guard scrollTargetWindowId != nil, let targetContent, let scroll = targetContent.scrollPresentation,
              !scroll.isWrapped || targetContent.wrappedResidentAnchor != nil else {
            // Windowed wrap has no exact visual rank or global bounds. Keep sending
            // whole rows, but don't park a fractional position that was never shown.
            scrollTrackpadWindowId = nil
            scrollPixelOffset.y = 0
            clearElasticScroll()
            return
        }
        scrollTrackpadWindowId = targetContent.windowId
        if let anchor = targetContent.residentAnchorRank, let maxTop = targetContent.residentMaxTop {
            let height = effectiveCellHeight
            let bounds = (-CGFloat(anchor) * height)...(CGFloat(max(maxTop - anchor, 0)) * height)
            applyResidentTrackpadOffset(previousY - deltaY, in: bounds, pendingLines: pendingLines)
        } else {
            let compensatedOffsetY = scrollAccumulator.pixelOffsetY + CGFloat(pendingLines) * effectiveCellHeight
            let bounds = Self.presentationScrollBounds(for: targetContent, scrollPresentation: scroll)
            let translation = Self.presentationScrollTranslation(
                scrollPresentation: scroll, scrollOffsetY: compensatedOffsetY,
                scrollDeltaY: deltaY,
                payloadOverscanBefore: bounds.payloadBefore, payloadOverscanAfter: bounds.payloadAfter,
                boundaryBefore: bounds.boundaryBefore, boundaryAfter: bounds.boundaryAfter
            )
            applyPresentationTranslation(translation, content: targetContent, pendingLines: pendingLines)
        }
    }

    private func applyTrackpadDeltaWithHiddenRows(
        _ deltaY: CGFloat, content: CommittedWindow, anchor: Int, maxTop: Int, selecting: Bool
    ) {
        let windowId = content.windowId
        let height = effectiveCellHeight
        let wireRank = anchor + pendingVerticalLineOffset(for: windowId, in: content)
        let maxRank = max(maxTop, anchor)
        let wireDelta = scrollAccumulator.accumulateBoundedVertical(
            deltaY: deltaY, cellHeight: height, before: wireRank, after: maxRank - wireRank
        )
        if wireDelta != 0 {
            sendAnchoredVerticalScrollIntent(
                windowId: windowId, wireDelta: wireDelta, in: content, suppressLocalPrediction: selecting
            )
        }
        if selecting {
            clearElasticScroll()
            return
        }
        guard let last = hiddenTrackpadRows[windowId]?.indices.last else { return }

        // The wire may already be at EOF while the viewport still shows an earlier
        // rank. Move what is shown by this sample without borrowing the wire remainder.
        let limits = 0...CGFloat(maxRank)
        let shown = projectedTrackpadRank(windowId: windowId, content: content, anchor: anchor, bounds: limits)
        let rows = -deltaY / height
        let requested = shown + rows
        let bounded = min(max(requested, limits.lowerBound), limits.upperBound)
        var motion = hiddenTrackpadRows[windowId]?[last].visibleMotion ?? ClampedTrackpadMotion(bounds: limits)
        motion.advance(by: rows, in: limits)
        hiddenTrackpadRows[windowId]?[last].visibleMotion = motion
        scrollTrackpadWindowId = windowId
        scrollPixelOffset.y = (bounded - CGFloat(anchor)) * height
        applyResidentElasticPull((requested - bounded) * height)
    }

    /// Only genuine overscroll moves after release. The pane retains its in-bounds
    /// remainder while pending rows reconcile on the frames that carry their acknowledgements.
    private func finishSmoothScrollGesture() {
        if scrollElasticOffsetY != 0 {
            scrollElasticAnimator.start(offset: scrollElasticOffsetY, duration: Self.scrollElasticSpringBackDuration)
            if !scrollElasticAnimator.isActive { clearElasticScroll() }
        }
        if scrollTrackpadWindowId == nil { scrollPixelOffset.y = 0 }
        scrollTargetWindowId = nil
    }

    func stopScrollMotionForReduceMotion() {
        guard scrollTrackpadWindowId != nil else {
            resetSmoothScrollState()
            return
        }
        let prior = localScrollPresentation
        clearElasticScroll()
        resetHorizontalScrollPresentation()
        if localScrollPresentation != prior { invalidateLocalPresentation() }
    }

    /// Instantly resets all smooth-scroll and animation state to the grid (Reduce Motion / cleanup).
    func hardResetSmoothScroll() {
        // Trackpad and thumb-drag are mutually exclusive (the scrollWheel guard ignores wheel input
        // while a drag is button-held), so no session is expected here; drop it defensively.
        thumbDragSession = nil
        resetSmoothScrollState()
    }

    private func resetScrollReconciliation(for windowId: UInt16? = nil) {
        if let windowId {
            pendingVerticalScrolls.removeValue(forKey: windowId)
            hiddenTrackpadRows.removeValue(forKey: windowId)
            verticalScrollDirections.removeValue(forKey: windowId)
        } else {
            pendingVerticalScrolls.removeAll()
            hiddenTrackpadRows.removeAll()
            verticalScrollDirections.removeAll()
        }
    }

    private func cancelScrollAnimations() {
        scrollSettleAnimator.cancel()
        scrollSettleWindowId = nil
        clearElasticScroll()
    }

    private func clearElasticScroll() {
        scrollElasticAnimator.cancel()
        scrollElasticWindowId = nil
        scrollElasticOffsetY = 0
        scrollElasticRawDistance = 0
    }

    private func discardTrackpadVerticalRemainder() {
        scrollTrackpadWindowId = nil
        trackpadRemainderDuringSelection = nil
        scrollAccumulator.snapVertical()
    }

    private func holdTrackpadRestDuringSelection() {
        guard scrollTrackpadWindowId != nil, trackpadRemainderDuringSelection == nil else { return }
        trackpadRemainderDuringSelection = scrollAccumulator.pixelOffsetY
        // The rest is already on screen. Only new drag-time input earns more whole rows.
        scrollAccumulator.snapVertical()
    }

    /// Begins discrete-wheel easing: decays `residual` px to the grid while the draw loop
    /// reconciles pending vertical scrolls against `windowId`'s committed anchor.
    private func beginScrollSettle(windowId: UInt16, residual: CGFloat, duration: CFTimeInterval) {
        scrollSettleWindowId = windowId
        let content = dispatcher.committedEditorSnapshot?.content(for: windowId)
        if let content { reconcilePendingVerticalScroll(against: content) }
        let pendingLines = pendingVerticalLineOffset(for: windowId, in: content)
        scrollSettleAnimator.start(offset: residual, duration: duration)
        // Reflect the seeded offset immediately so this frame is continuous with the last.
        scrollPixelOffset = CGPoint(
            x: scrollPixelOffset.x,
            y: boundedScrollOffset(residual + CGFloat(pendingLines) * effectiveCellHeight, content: content)
        )
    }

    private func allocateVerticalScrollSeq() -> UInt32 {
        verticalScrollSequence = verticalScrollSequence == UInt32.max ? 1 : verticalScrollSequence + 1
        return verticalScrollSequence
    }

    private func sendAnchoredVerticalScrollIntent(
        windowId: UInt16,
        wireDelta: Int16,
        in content: CommittedWindow?,
        suppressLocalPrediction: Bool
    ) {
        let direction: UInt8 = wireDelta > 0 ? 0 : 1
        let scroll = content?.scrollPresentation
        let currentEpoch = scroll?.contentEpoch ?? content?.contentEpoch ?? 0
        if let existing = pendingVerticalScrolls[windowId], !pendingMatches(existing, content: content) {
            pendingVerticalScrolls.removeValue(forKey: windowId)
        }
        let seq = allocateVerticalScrollSeq()
        let committedRank = content?.residentAnchorRank ?? content?.presentationRowOrigin ?? 0
        let isResident = content?.rowStoreMode.isResident == true
        // Resident intents seek an absolute target, including earlier unacknowledged
        // input even when selection keeps it out of the local presentation.
        let existingLines = isResident || !suppressLocalPrediction ? pendingVerticalLineOffset(for: windowId, in: content) : 0
        let requestedRank = committedRank + existingLines
        let requested = Int(wireDelta)

        let target: (line: UInt32, offset: UInt16, rowID: UInt64)?
        if let content, isResident {
            let maxRank = max(content.residentMaxTop ?? requestedRank, requestedRank)
            let nextRank = min(max(requestedRank + requested, 0), maxRank)
            target = content.scrollTarget(atVisibleRank: nextRank)
        } else if let content, let resolved = content.scrollTarget(atVisibleRank: requestedRank + requested) {
            target = resolved
        } else {
            target = nil
        }

        let sent = encoder.send(.scrollBatch(
            windowID: windowId,
            flags: target != nil ? 1 : 0,
            deltaLines: wireDelta,
            direction: direction,
            seq: seq,
            anchorLine: target?.line ?? 0,
            anchorOffset: target?.offset ?? 0,
            bufferSequence: scroll?.bufferSequence ?? 0,
            authoritativeScrollSeq: scroll?.authoritativeScrollSeq ?? 0,
            foldGeneration: scroll?.foldGeneration ?? 0,
            contentEpoch: currentEpoch
        ))
        guard sent.wasAccepted else { return }
        verticalScrollDirections[windowId] = wireDelta > 0 ? 1 : -1

        guard !suppressLocalPrediction || isResident else {
            return
        }
        if let target {
            let pending = PendingVerticalScroll(
                seq: seq,
                anchorLine: target.line,
                anchorOffset: target.offset,
                anchorRowID: target.rowID,
                bufferSequence: scroll?.bufferSequence ?? 0,
                authoritativeScrollSeq: scroll?.authoritativeScrollSeq ?? 0,
                foldGeneration: scroll?.foldGeneration ?? 0,
                contentEpoch: currentEpoch,
                windowedFallbackBatches: []
            )
            if suppressLocalPrediction, isResident {
                let previous = pendingVerticalScrolls[windowId]
                if let last = hiddenTrackpadRows[windowId]?.indices.last,
                   let run = hiddenTrackpadRows[windowId]?[last], run.visibleMotion == nil, run.through.seq == previous?.seq {
                    hiddenTrackpadRows[windowId]?[last].through = pending
                } else {
                    let remainder = scrollTrackpadWindowId == windowId ? trackpadRemainderDuringSelection ?? 0 : 0
                    hiddenTrackpadRows[windowId, default: []].append(HiddenTrackpadRows(
                        before: previous, through: pending, entryFraction: remainder / effectiveCellHeight
                    ))
                }
            }
            pendingVerticalScrolls[windowId] = pending
        } else if !suppressLocalPrediction {
            let prev = pendingVerticalScrolls[windowId]
            let anchorTop = scroll?.anchorTop ?? 0
            var batches: [(seq: UInt32, deltaRows: Int)]
            if let prev, !prev.windowedFallbackBatches.isEmpty {
                batches = prev.windowedFallbackBatches
            } else if let prev, existingLines != 0 {
                batches = [(seq: prev.seq, deltaRows: existingLines)]
            } else {
                batches = []
            }
            batches.append((seq: seq, deltaRows: requested))
            let totalFallback = batches.reduce(0) { $0 + $1.deltaRows }
            pendingVerticalScrolls[windowId] = PendingVerticalScroll(
                seq: seq,
                anchorLine: UInt32(max(0, Int(anchorTop) + totalFallback)),
                anchorOffset: 0,
                anchorRowID: 0,
                bufferSequence: scroll?.bufferSequence ?? 0,
                authoritativeScrollSeq: scroll?.authoritativeScrollSeq ?? 0,
                foldGeneration: scroll?.foldGeneration ?? 0,
                contentEpoch: currentEpoch,
                windowedFallbackBatches: batches
            )
        }
    }

    private func pendingMatches(_ pending: PendingVerticalScroll, content: CommittedWindow?) -> Bool {
        guard let content else { return true }
        guard let scroll = content.scrollPresentation else { return false }
        if scroll.authoritativeScrollSeq != pending.authoritativeScrollSeq { return false }
        if scroll.contentEpoch != pending.contentEpoch, scroll.resetRequired { return false }
        return true
    }

    /// Reconciles `pendingVerticalScrolls[windowId]` against a committed frame using explicit BEAM `scrollAck`
    /// and splice-based line rebasing (`Scroll.tla` `Receive`), eliminating anchor-delta guessing.
    private func reconcilePendingVerticalScroll(against content: CommittedWindow) {
        if let pending = pendingVerticalScrolls[content.windowId] {
            pendingVerticalScrolls[content.windowId] = reconciledVerticalScroll(pending, against: content)
        }
        let windowId = content.windowId
        guard let indices = hiddenTrackpadRows[windowId]?.indices else { return }
        for index in indices.reversed() {
            guard let run = hiddenTrackpadRows[windowId]?[index],
                  let through = reconciledVerticalScroll(run.through, against: content) else {
                hiddenTrackpadRows[windowId]?.remove(at: index)
                continue
            }
            hiddenTrackpadRows[windowId]?[index].through = through
            if let before = run.before {
                hiddenTrackpadRows[windowId]?[index].before = reconciledVerticalScroll(before, against: content)
            }
        }
        if hiddenTrackpadRows[windowId]?.isEmpty == true { hiddenTrackpadRows.removeValue(forKey: windowId) }
    }

    private func reconciledVerticalScroll(_ previous: PendingVerticalScroll, against content: CommittedWindow) -> PendingVerticalScroll? {
        guard let scroll = content.scrollPresentation, scroll.scrollAck < previous.seq,
              pendingMatches(previous, content: content) else { return nil }
        let windowId = content.windowId
        var pending = previous

        if scroll.bufferSequence != pending.bufferSequence {
            let maxLine: UInt32
            if content.rowStoreMode.isResident {
                if let maxRank = content.residentMaxTop,
                   let target = content.scrollTarget(atVisibleRank: maxRank) {
                    maxLine = target.line
                } else {
                    maxLine = content.lastTextSourceLine
                }
            } else {
                let totalLines = content.paneGeometry?.viewport.totalLines ?? 1
                maxLine = totalLines > 0 ? totalLines - 1 : 0
            }
            pending.anchorLine = dispatcher.rebaseScrollLine(
                pending.anchorLine,
                windowId: windowId,
                fromBufferSequence: pending.bufferSequence,
                toBufferSequence: scroll.bufferSequence,
                maxTextLine: maxLine
            )
            pending.bufferSequence = scroll.bufferSequence
        }

        if content.rowStoreMode.isResident {
            // A reflow can temporarily hide a continuation. Keep the requested offset until acknowledgement.
            guard content.committedResidentClampedRank(
                anchorLine: pending.anchorLine,
                visualRowOffset: pending.anchorOffset
            ) != nil else { return nil }
        } else if !pending.windowedFallbackBatches.isEmpty {
            pending.windowedFallbackBatches.removeAll { $0.seq <= scroll.scrollAck }
        }

        return pending
    }

    private func pendingVerticalLineOffset(for windowId: UInt16, in content: CommittedWindow?) -> Int {
        verticalLineOffset(for: pendingVerticalScrolls[windowId], in: content)
    }

    /// Start from the current committed anchor plus any earlier visible prediction.
    /// Ignore later hidden batches, but replay the visible stretches between them.
    private func projectedTrackpadRank(
        windowId: UInt16, content: CommittedWindow, anchor: Int, bounds: ClosedRange<CGFloat>
    ) -> CGFloat {
        guard let runs = hiddenTrackpadRows[windowId], let first = runs.first else { return CGFloat(anchor) }
        let prefix = CGFloat(anchor + verticalLineOffset(for: first.before, in: content)) + first.entryFraction
        let rank = runs.reduce(min(max(prefix, bounds.lowerBound), bounds.upperBound)) { rank, run in
            run.visibleMotion?.applied(to: rank) ?? rank
        }
        return min(max(rank, bounds.lowerBound), bounds.upperBound)
    }

    private func verticalLineOffset(for pending: PendingVerticalScroll?, in content: CommittedWindow?) -> Int {
        guard let pending, let content, pendingMatches(pending, content: content) else { return 0 }
        if content.rowStoreMode.isResident {
            guard let committedRank = content.residentAnchorRank,
                  let rank = content.committedResidentClampedRank(
                      anchorLine: pending.anchorLine,
                      visualRowOffset: pending.anchorOffset
                  ) else { return 0 }
            let limit = max(content.residentMaxTop ?? rank, committedRank)
            let clamped = min(rank, limit)
            return clamped - committedRank
        }
        if !pending.windowedFallbackBatches.isEmpty {
            return pending.windowedFallbackBatches.reduce(0) { $0 + $1.deltaRows }
        }
        if let targetRank = content.residentRank(anchorLine: pending.anchorLine, visualRowOffset: Int(pending.anchorOffset)) {
            return targetRank - content.presentationRowOrigin
        }
        guard let anchorTop = content.scrollPresentation?.anchorTop else { return 0 }
        return Int(pending.anchorLine) - Int(anchorTop)
    }

    /// The requested position still includes motion the clamped whole-row target
    /// could not accept. Keep that excess separate, never as carry into the next touch.
    private func applyResidentTrackpadOffset(_ requestedY: CGFloat, in bounds: ClosedRange<CGFloat>, pendingLines: Int) {
        let excess = requestedY - min(max(requestedY, bounds.lowerBound), bounds.upperBound)
        if excess != 0 {
            scrollAccumulator.snapVertical()
        }
        let offsetY = CGFloat(pendingLines) * effectiveCellHeight + scrollAccumulator.pixelOffsetY
        scrollPixelOffset.y = min(max(offsetY, bounds.lowerBound), bounds.upperBound)
        applyResidentElasticPull(excess)
    }

    private func applyResidentElasticPull(_ excess: CGFloat) {
        if excess != 0, scrollAnimateEnabled {
            scrollElasticRawDistance += excess
            scrollElasticWindowId = scrollTrackpadWindowId
            scrollElasticOffsetY = PresentationScrollAnimator.rubberBandOffset(
                rawDistance: scrollElasticRawDistance, limit: effectiveCellHeight * Self.scrollElasticLimitCells
            )
        } else {
            clearElasticScroll()
        }
    }

    /// A precise stop shifts the first committed row up by a fraction the BEAM cannot see.
    /// Only a keyboard echo can ask to reveal it. Preserve whole rows awaiting an acknowledgement.
    func revealCursorAtTrackpadRest() {
        guard let windowId = scrollTrackpadWindowId, scrollTargetWindowId == nil,
              !isSelectionDragActive, scrollAccumulator.pixelOffsetY > 0,
              let surface = dispatcher.committedEditorSnapshot?.activeSurface, surface.windowId == windowId else { return }
        if let cursor = surface.residentSemantics?.cursor {
            guard cursor.eligible,
                  surface.content.hiddenRows.visibleRank(ofStoreIndex: Int(cursor.row)) == surface.visibleRanks.lowerBound else { return }
        } else {
            guard surface.content.cursorVisible, surface.content.cursorRow == 0 else { return }
        }
        scrollAccumulator.snapVertical()
    }

    private func projectTrackpadOffset(windowId: UInt16, content: CommittedWindow?) {
        if hiddenTrackpadRows[windowId] != nil, let content,
           let anchor = content.residentAnchorRank, let maxTop = content.residentMaxTop {
            let bounds = 0...CGFloat(max(anchor, maxTop))
            let rank = projectedTrackpadRank(windowId: windowId, content: content, anchor: anchor, bounds: bounds)
            scrollPixelOffset.y = (rank - CGFloat(anchor)) * effectiveCellHeight
            return
        }
        let ownsRest = scrollTrackpadWindowId == windowId
        let pendingLines = ownsRest || !isSelectionDragActive ? pendingVerticalLineOffset(for: windowId, in: content) : 0
        let wholeRowsY = CGFloat(pendingLines) * effectiveCellHeight
        var remainder = ownsRest ? (trackpadRemainderDuringSelection ?? scrollAccumulator.pixelOffsetY) : 0
        let offsetY = wholeRowsY + remainder
        scrollPixelOffset.y = boundedScrollOffset(offsetY, content: content)
        if content?.rowStoreMode.isResident == true, remainder != 0, scrollPixelOffset.y < offsetY {
            // A changed layout can move the edge under an otherwise valid remainder.
            remainder = max(0, scrollPixelOffset.y - wholeRowsY)
            if trackpadRemainderDuringSelection != nil {
                trackpadRemainderDuringSelection = remainder
            } else {
                scrollAccumulator.pixelOffsetY = remainder
            }
        }
        if scrollTargetWindowId == nil, pendingVerticalScrolls[windowId] == nil {
            if !isSelectionDragActive, let parked = trackpadRemainderDuringSelection {
                scrollAccumulator.pixelOffsetY = parked
                trackpadRemainderDuringSelection = nil
            }
            if remainder == 0, trackpadRemainderDuringSelection == nil { scrollTrackpadWindowId = nil }
        }
    }

    /// Projects the trackpad rest and advances any actual scroll animation one frame.
    ///
    /// Only motion needs a further draw. A stationary remainder waits for input or a commit.
    private func advancePresentationScrollAnimation(snapshot: CommittedEditorSnapshot, now: CFTimeInterval) -> Bool {
        if let windowId = scrollTrackpadWindowId ?? scrollTargetWindowId,
           let content = snapshot.content(for: windowId), content.scrollPresentation != nil {
            reconcilePendingVerticalScroll(against: content)
            projectTrackpadOffset(windowId: windowId, content: content)
        }
        var keepAnimating = false

        reconcilePendingHorizontalPans(in: snapshot)
        if let windowId = scrollHorizontalWindowId {
            if let content = snapshot.content(for: windowId),
               let scroll = content.scrollPresentation, scroll.canPanHorizontally, !scroll.isWrapped {
                let isLive = scrollTargetWindowId == windowId && trackpadGesture?.axis == .horizontal
                let residual = isLive ? scrollAccumulator.pixelOffsetX : scrollHorizontalAnimator.offset(now: now)
                scrollPixelOffset.x = horizontalPanOffset(for: content, residual: residual)
                if scrollHorizontalAnimator.isActive {
                    keepAnimating = true
                } else if !isLive, pendingHorizontalPans[windowId] == nil {
                    resetHorizontalScrollPresentation()
                }
            } else {
                resetHorizontalScrollPresentation()
            }
        }

        if let windowId = scrollSettleWindowId {
            let content = snapshot.content(for: windowId)
            if let content {
                reconcilePendingVerticalScroll(against: content)
            }
            let residual = scrollSettleAnimator.offset(now: now)
            let pendingLines = pendingVerticalLineOffset(for: windowId, in: content)
            let offsetY = residual + CGFloat(pendingLines) * effectiveCellHeight
            scrollPixelOffset.y = isSelectionDragActive ? 0 : boundedScrollOffset(offsetY, content: content)
            if scrollSettleAnimator.isActive {
                keepAnimating = true
            } else if pendingVerticalScrolls[windowId] == nil {
                // Fully settled: residual is exactly 0 and no pending vertical scroll remains.
                scrollSettleWindowId = nil
                scrollPixelOffset = CGPoint(x: scrollPixelOffset.x, y: 0)
            }
            // Otherwise the residual is done but whole (on-grid) lines are still committing;
            // keep reconciling on future BEAM frames, which drive their own redraws.
        }

        if scrollElasticAnimator.isActive {
            scrollElasticOffsetY = scrollElasticAnimator.offset(now: now)
            if scrollElasticAnimator.isActive {
                keepAnimating = true
            } else {
                clearElasticScroll()
            }
        }

        return keepAnimating
    }

    /// Projects a reconciled offset without repeating an input event's elastic pull.
    private func boundedScrollOffset(_ offsetY: CGFloat, content: CommittedWindow?) -> CGFloat {
        guard let content, let presentation = content.scrollPresentation else { return offsetY }
        let bounds = Self.presentationScrollBounds(for: content, scrollPresentation: presentation)
        return min(max(offsetY, -CGFloat(bounds.payloadBefore) * effectiveCellHeight), CGFloat(bounds.payloadAfter) * effectiveCellHeight)
    }

    /// Applies the pure translation decision to the live presentation offset and rubber band.
    private func applyPresentationTranslation(
        _ translation: ScrollTranslation,
        content: CommittedWindow,
        pendingLines: Int
    ) {
        switch translation {
        case .content(let offsetY):
            // Scrolling within real content: no rubber band.
            clearElasticScroll()
            scrollPixelOffset.y = boundedScrollOffset(offsetY, content: content)

        case .elastic(let pullDelta):
            let limit = effectiveCellHeight * Self.scrollElasticLimitCells
            // AC2: on the frame the elastic engages, fold the residual sub-line offset into the
            // rubber band instead of popping it to 0. Keep pending whole-line targets intact.
            let enteringElastic = scrollElasticRawDistance == 0 && scrollElasticOffsetY == 0
            if enteringElastic {
                let residual = scrollAccumulator.pixelOffsetY
                scrollAccumulator.snapVertical()
                if scrollAnimateEnabled, residual != 0 {
                    let sign: CGFloat = pullDelta >= 0 ? 1 : -1
                    scrollElasticRawDistance = sign * PresentationScrollAnimator.inverseRubberBandDistance(offset: abs(residual), limit: limit)
                }
            } else {
                scrollAccumulator.snapVertical()
            }

            if scrollAnimateEnabled {
                scrollElasticRawDistance += pullDelta
                scrollElasticWindowId = content.windowId
                scrollElasticOffsetY = PresentationScrollAnimator.rubberBandOffset(rawDistance: scrollElasticRawDistance, limit: limit)
            } else {
                clearElasticScroll()
            }
            let pendingOffsetY = CGFloat(pendingLines) * effectiveCellHeight
            scrollPixelOffset.y = boundedScrollOffset(pendingOffsetY, content: content)
        }
    }

    /// Discards local prediction when its pane receives an authoritative reset.
    /// Keeps any live `trackpadGesture` alive so fingers still on the trackpad keep scrolling cleanly.
    package func resetScrollPresentation(windowId: UInt16) {
        let prior = localScrollPresentation
        pendingHorizontalPans.removeValue(forKey: windowId)
        resetScrollReconciliation(for: windowId)
        if trackpadGesture?.windowId == windowId, trackpadGesture?.fingersLifted == true {
            trackpadGesture = nil
        }
        if scrollIndicatorTarget?.windowID == windowId || thumbDragSession?.windowId == windowId {
            discardCapturedScrollIndicator(requestDraw: false)
        }
        if scrollTargetWindowId == windowId || scrollTrackpadWindowId == windowId {
            scrollTargetWindowId = nil
            discardTrackpadVerticalRemainder()
            scrollPixelOffset.y = 0
        }
        if scrollSettleWindowId == windowId {
            scrollSettleWindowId = nil
            scrollSettleAnimator.cancel()
            scrollPixelOffset.y = 0
        }
        if scrollElasticWindowId == windowId { clearElasticScroll() }
        if scrollHorizontalWindowId == windowId {
            resetHorizontalScrollPresentation()
        }
        if localScrollPresentation != prior { invalidateLocalPresentation() }
    }

    /// Resets the trackpad smooth-scroll state (offset, target, animations). It deliberately does
    /// NOT clear an in-flight thumb drag. Reset paths that must discard a held thumb drag
    /// call `cancelThumbDragWithFlush()` instead so its position is never dropped.
    func resetSmoothScrollState(requestDraw: Bool = true) {
        let redraw = requestDraw && localScrollPresentation != nil
        discardTrackpadVerticalRemainder()
        scrollPixelOffset = .zero
        scrollTargetWindowId = nil
        trackpadGesture = nil
        resetHorizontalScrollPresentation()
        cancelScrollAnimations()
        resetScrollReconciliation()
        if redraw { invalidateLocalPresentation() }
    }

    func clearSmoothScrollStateIfTargetWindowMissing() {
        guard let availableWindowIds = dispatcher.visibleEditorSnapshot?.windowIds else { return }
        clearSmoothScrollStateIfTargetWindowMissing(availableWindowIds: availableWindowIds, requestDraw: true)
    }

    func clearSmoothScrollStateIfTargetWindowMissing(in snapshot: CommittedEditorSnapshot) {
        clearSmoothScrollStateIfTargetWindowMissing(availableWindowIds: snapshot.windowIds, requestDraw: false)
    }

    private func clearSmoothScrollStateIfTargetWindowMissing(availableWindowIds: Set<UInt16>, requestDraw: Bool) {
        for windowId in hiddenTrackpadRows.keys where !availableWindowIds.contains(windowId) {
            hiddenTrackpadRows.removeValue(forKey: windowId)
            pendingVerticalScrolls.removeValue(forKey: windowId)
        }
        // The captured scrollbar and the wheel can belong to different panes.
        if let target = scrollIndicatorTarget?.windowID ?? thumbDragSession?.windowId, !availableWindowIds.contains(target) {
            discardCapturedScrollIndicator(requestDraw: requestDraw)
        }
        if Self.missingPresentationWindow(
            candidateWindowIds: [scrollTargetWindowId, scrollTrackpadWindowId, scrollSettleWindowId,
                                 scrollElasticWindowId, scrollHorizontalWindowId, trackpadGesture?.windowId],
            availableWindowIds: availableWindowIds
        ) {
            resetSmoothScrollState(requestDraw: requestDraw)
        }
    }

    /// Returns true when any non-nil presentation window is no longer available (frame missing or
    /// content dropped), so the caller can clear stale offset/animation state. Pure for testability.
    package nonisolated static func missingPresentationWindow(candidateWindowIds: [UInt16?], availableWindowIds: Set<UInt16>) -> Bool {
        candidateWindowIds.compactMap { $0 }.contains { !availableWindowIds.contains($0) }
    }

    func smoothScrollTargetWindowId(row: Int16, col: Int16) -> UInt16? {
        if let snapshot = editorPresentationSnapshot {
            let rowValue = Int(row)
            let colValue = Int(col)
            let geometry = snapshot.surfaces
                .map(\.paneGeometry)
                .filter { rowColInCellRect(row: rowValue, col: colValue, rect: $0.contentRect) }
                .max { lhs, rhs in lhs.contentRect.col < rhs.contentRect.col }
            if let geometry { return geometry.windowId }
            return EditorNSView.smoothScrollTargetWindowId(row: row, col: col, windowGutters: snapshot.windowGutters)
        }

        return EditorNSView.smoothScrollTargetWindowId(row: row, col: col, windowGutters: editorPresentationSnapshot?.windowGutters ?? [:])
    }

    /// Result of classifying a vertical scroll delta against the pane's content and boundaries.
    package enum ScrollTranslation: Equatable {
        case content(offsetY: CGFloat)
        case elastic(pullDelta: CGFloat)
    }

    package struct PresentationScrollBounds: Equatable {
        package let payloadBefore: Int
        package let payloadAfter: Int
        package let boundaryBefore: Int
        package let boundaryAfter: Int

        package static let zero = PresentationScrollBounds(payloadBefore: 0, payloadAfter: 0, boundaryBefore: 0, boundaryAfter: 0)
    }

    /// Classifies a vertical scroll delta as in-content or overscroll (rubber band).
    ///
    /// The rubber-band magnitude is no longer computed here: the caller maps accumulated pull
    /// through `PresentationScrollAnimator.rubberBandOffset` so the curve is asymptotic and the
    /// spring-back animation can own the offset on release (AC2).
    package nonisolated static func presentationScrollTranslation(
        scrollPresentation: GUIScrollPresentation?,
        scrollOffsetY: CGFloat,
        scrollDeltaY: CGFloat,
        payloadOverscanBefore: Int,
        payloadOverscanAfter: Int,
        boundaryBefore: Int,
        boundaryAfter: Int
    ) -> ScrollTranslation {
        guard scrollPresentation != nil else { return .content(offsetY: scrollOffsetY) }
        guard scrollDeltaY != 0 else { return .content(offsetY: scrollOffsetY) }

        let pullingTowardBefore = scrollDeltaY > 0
        let pullingTowardAfter = scrollDeltaY < 0
        let hasRenderablePayload =
            (pullingTowardBefore && payloadOverscanBefore > 0) ||
            (pullingTowardAfter && payloadOverscanAfter > 0)
        if hasRenderablePayload {
            return .content(offsetY: scrollOffsetY)
        }

        let pullingPastTop = pullingTowardBefore && boundaryBefore == 0
        let pullingPastBottom = pullingTowardAfter && boundaryAfter == 0
        guard pullingPastTop || pullingPastBottom else {
            return .content(offsetY: 0)
        }

        return .elastic(pullDelta: -scrollDeltaY)
    }

    /// How many lines of a discrete wheel event may be predicted locally in an unwrapped pane.
    /// `before`/`after` come from `presentationScrollBoundaryAvailability`, which reports 0 or 1
    /// (whether any content lies above or below), so the prediction is at most one line: the
    /// first line eases on the frame the event arrives, and any further accelerated lines arrive
    /// with the committed frame. A line into a document edge is never predicted, because the BEAM
    /// can never commit it and the residual would park content off-grid. The scroll intent always
    /// sends in full.
    package nonisolated static func discreteTickPrediction(lineDelta: Int, boundaryBefore: Int, boundaryAfter: Int) -> Int {
        if lineDelta < 0 { return -min(-lineDelta, max(boundaryBefore, 0)) }
        if lineDelta > 0 { return min(lineDelta, max(boundaryAfter, 0)) }
        return 0
    }

    package nonisolated static func presentationScrollBounds(
        for windowContent: CommittedWindow?,
        scrollPresentation: GUIScrollPresentation?
    ) -> PresentationScrollBounds {
        guard let scrollPresentation else { return .zero }
        if scrollPresentation.isWrapped {
            guard let anchor = windowContent?.wrappedResidentAnchor,
                  let maxTop = windowContent?.residentMaxTop else { return .zero }
            let after = maxTop - anchor
            return PresentationScrollBounds(
                payloadBefore: anchor, payloadAfter: after,
                boundaryBefore: anchor > 0 ? 1 : 0, boundaryAfter: after > 0 ? 1 : 0
            )
        }

        let before = windowContent.map {
            CoreTextMetalRenderer.presentationOverscanBeforeRows($0)
        } ?? CoreTextMetalRenderer.scrollOverscanBefore(scrollPresentation)

        let totalLines = windowContent?.paneGeometry?.viewport.totalLines
        let wholeDocument = wholeDocumentScrollRange(for: windowContent, scrollPresentation: scrollPresentation)

        let payloadAfter: Int
        if let windowContent {
            let visibleRows = presentationPayloadVisibleRows(for: windowContent)
            if let wholeDocument {
                // The pane holds the whole document, so the local scroll runs to the BEAM's last top, the last line of text at
                // the top, from any committed top. Stopping at the last full page would let the BEAM's echo move the view on.
                payloadAfter = max(wholeDocument.lastTop - wholeDocument.top, 0)
            } else if visibleRows > 0 {
                payloadAfter = max(windowContent.presentationRowCount - visibleRows - before, 0)
            } else {
                payloadAfter = max(0, Int(scrollPresentation.overscanEndLine) - Int(scrollPresentation.visibleEndLine))
            }
        } else {
            payloadAfter = max(0, Int(scrollPresentation.overscanEndLine) - Int(scrollPresentation.visibleEndLine))
        }

        let hasContentBefore: Bool
        if let rank = windowContent?.residentAnchorRank {
            hasContentBefore = rank > 0 || before > 0
        } else {
            hasContentBefore = scrollPresentation.anchorTop > 0 || scrollPresentation.anchorVisualRowOffset > 0 || before > 0
        }
        let hasContentAfter: Bool
        if let wholeDocument {
            hasContentAfter = wholeDocument.top < wholeDocument.lastTop || payloadAfter > 0
        } else if let totalLines, totalLines > 0 {
            hasContentAfter = scrollPresentation.visibleEndLine < totalLines || payloadAfter > 0
        } else {
            hasContentAfter = payloadAfter > 0
        }

        return PresentationScrollBounds(
            payloadBefore: before,
            payloadAfter: payloadAfter,
            boundaryBefore: hasContentBefore ? 1 : 0,
            boundaryAfter: hasContentAfter ? 1 : 0
        )
    }

    /// The committed top and the last top a scroll past the end may reach, for an unwrapped pane that holds the whole document.
    ///
    /// An unwrapped resident store counts visible ranks, so a closed fold is one row. A windowed pane whose overscan covers the document counts lines. Other panes return nil.
    nonisolated static func wholeDocumentScrollRange(
        for windowContent: CommittedWindow?,
        scrollPresentation: GUIScrollPresentation
    ) -> (top: Int, lastTop: Int)? {
        if let windowContent, windowContent.rowStoreMode == .resident,
           let rank = windowContent.residentAnchorRank, let lastTop = windowContent.residentMaxTop {
            return (rank, lastTop)
        }
        guard let windowContent, let totalLines = windowContent.paneGeometry?.viewport.totalLines,
              EditorScrollTrack.isUnwrappedResident(scrollPresentation, totalLines: totalLines) else { return nil }
        // Count the payload's rows, as the BEAM counts visible lines: a closed fold is one row, so its hidden lines never
        // stretch the limit. The last line of text may come to the top, or further down when the rows from it do not fit
        // the pane (`Viewport.last_scroll_top/3`).
        let top = CoreTextMetalRenderer.presentationOverscanBeforeRows(windowContent)
        let count = windowContent.presentationRowCount
        let lastLine = windowContent.windowedLastTextLineIndex ?? max(count - 1, 0)
        let visibleRows = Int(windowContent.paneGeometry?.viewport.rows ?? 0)
        return (top, max(lastLine, count - visibleRows, top))
    }

    package nonisolated static func presentationScrollBoundaryAvailability(
        for windowContent: CommittedWindow?,
        scrollPresentation: GUIScrollPresentation?
    ) -> (before: Int, after: Int) {
        let bounds = presentationScrollBounds(for: windowContent, scrollPresentation: scrollPresentation)
        return (bounds.boundaryBefore, bounds.boundaryAfter)
    }

    package nonisolated static func presentationScrollPayloadOverscanBounds(
        for windowContent: CommittedWindow?,
        scrollPresentation: GUIScrollPresentation?
    ) -> (before: Int, after: Int) {
        let bounds = presentationScrollBounds(for: windowContent, scrollPresentation: scrollPresentation)
        return (bounds.payloadBefore, bounds.payloadAfter)
    }

    nonisolated static func presentationPayloadVisibleRows(for windowContent: CommittedWindow) -> Int {
        if let geometry = windowContent.paneGeometry {
            let textRows = Int(geometry.textRect.height)
            if textRows > 0 { return textRows }
            let viewportRows = Int(geometry.viewport.rows)
            if viewportRows > 0 { return viewportRows }
            let contentRows = Int(geometry.contentRect.height)
            if contentRows > 0 { return contentRows }
        }
        return 0
    }

    nonisolated static func presentationScrollOverscanBounds(
        for windowContent: CommittedWindow?,
        scrollPresentation: GUIScrollPresentation?
    ) -> (before: Int, after: Int) {
        presentationScrollBoundaryAvailability(for: windowContent, scrollPresentation: scrollPresentation)
    }

    package nonisolated static func smoothScrollTargetWindowId(row: Int16, col: Int16, windowGutters: [UInt16: CommittedGutter]) -> UInt16? {
        guard row >= 0, col >= 0 else { return nil }
        let rowValue = Int(row)
        let colValue = Int(col)
        let rowMatches = windowGutters.values.filter { gutter in
            let startRow = Int(gutter.contentRow)
            let endRow = startRow + Int(gutter.contentHeight)
            let startCol = Int(gutter.contentCol)
            let endCol = startCol + Int(gutter.contentWidth)
            return rowValue >= startRow && rowValue < endRow && colValue >= startCol && colValue < endCol
        }
        guard !rowMatches.isEmpty else { return nil }

        return rowMatches
            .max { lhs, rhs in lhs.contentCol < rhs.contentCol }?
            .windowId
    }

    /// Discrete mouse wheel. AppKit reports a notched wheel's `scrollingDeltaY` in lines, already
    /// scaled by the system scroll speed and wheel acceleration, and NSScrollView moves that many
    /// lines. Minga does the same so a slow notch moves about one line and a fast spin moves many.
    private func handleDiscreteScroll(event: NSEvent, row: Int16, col: Int16, mods: UInt8) {
        if scrollTargetWindowId == nil {
            trackpadGesture = nil
        }
        // AppKit's positive deltaY scrolls up; Minga's positive line delta scrolls down.
        let lineDelta = -Self.discreteWheelLines(event.scrollingDeltaY)
        if lineDelta != 0 {
            if let windowID = smoothScrollTargetWindowId(row: row, col: col) {
                let wire = Int16(clamping: lineDelta)
                let windowContent = dispatcher.committedEditorSnapshot?.content(for: windowID)
                if let windowContent { reconcilePendingVerticalScroll(against: windowContent) }
                if isSelectionDragActive {
                    holdTrackpadRestDuringSelection()
                } else {
                    if scrollTargetWindowId == nil { discardTrackpadVerticalRemainder() }
                    if scrollSettleWindowId != windowID {
                        scrollSettleAnimator.cancel()
                        scrollSettleWindowId = nil
                        scrollPixelOffset.y = 0
                    }
                }
                let beforeLines = pendingVerticalLineOffset(for: windowID, in: windowContent)
                sendAnchoredVerticalScrollIntent(
                    windowId: windowID,
                    wireDelta: wire,
                    in: windowContent,
                    suppressLocalPrediction: isSelectionDragActive
                )
                let afterLines = pendingVerticalLineOffset(for: windowID, in: windowContent)
                let actualStep = afterLines - beforeLines
                seedDiscreteScrollAnimation(windowId: windowID, actualStep: actualStep)
            } else {
                let button = lineDelta > 0 ? MOUSE_SCROLL_DOWN : MOUSE_SCROLL_UP
                for _ in 0..<min(abs(lineDelta), Self.maxDiscreteWheelLines) {
                    sendWheelMouse(button, row: row, col: col, mods: mods)
                }
            }
        }
        let columnDelta = Self.discreteWheelLines(event.scrollingDeltaX)
        guard columnDelta != 0 else { return }
        if let windowID = smoothScrollTargetWindowId(row: row, col: col) {
            guard let content = dispatcher.committedEditorSnapshot?.content(for: windowID),
                  let scroll = content.scrollPresentation, scroll.canPanHorizontally, !scroll.isWrapped else { return }
            if let owner = scrollTrackpadWindowId, owner != windowID {
                discardTrackpadVerticalRemainder()
                scrollPixelOffset.y = 0
            }
            scrollHorizontalAnimator.cancel()
            scrollAccumulator.snapHorizontal()
            applyHorizontalWheelDelta(CGFloat(columnDelta) * cellWidth, content: content, scroll: scroll)
        } else {
            let button = columnDelta > 0 ? MOUSE_SCROLL_LEFT : MOUSE_SCROLL_RIGHT
            for _ in 0..<min(abs(columnDelta), Self.maxDiscreteWheelLines) {
                sendWheelMouse(button, row: row, col: col, mods: mods)
            }
        }
    }

    /// Caps the per-event fallback for surfaces that take one wheel press per line.
    nonisolated static let maxDiscreteWheelLines = 64

    /// Lines (or columns) one notched-wheel event moves, signed like the AppKit delta. A notch always
    /// moves at least one line, so a slow fractional notch is never swallowed; larger accelerated
    /// deltas round to the nearest whole line.
    package nonisolated static func discreteWheelLines(_ delta: CGFloat) -> Int {
        guard delta != 0, delta.isFinite else { return 0 }
        let lines = max(1, Int(min(abs(delta), 32767).rounded(.toNearestOrAwayFromZero)))
        return delta > 0 ? lines : -lines
    }

    /// AC3: eases a discrete-wheel line motion locally on the same frame it arrives instead of
    /// teleporting at round-trip latency, using explicit BEAM `scrollAck` reconciliation.
    private func seedDiscreteScrollAnimation(windowId: UInt16, actualStep: Int) {
        guard !isSelectionDragActive else { return }
        // Never fight a live trackpad gesture; discrete and precise input are mutually exclusive.
        guard scrollTargetWindowId == nil, effectiveCellHeight > 0 else { return }
        guard pendingVerticalScrolls[windowId] != nil else { return }

        // A discrete tick supersedes an elastic rebound. Clear it before seeding the settle so a
        // rebound owned by another pane cannot be combined with this pane's presentation offset.
        clearElasticScroll()

        // Extend any in-flight settle from its current position so rapid ticks accumulate smoothly.
        let residualNow = scrollAnimateEnabled ? scrollSettleAnimator.offset() : 0
        let residual = scrollAnimateEnabled ? (residualNow - CGFloat(actualStep) * effectiveCellHeight) : 0
        let duration = scrollAnimateEnabled ? Self.scrollDiscreteTickDuration : 0
        beginScrollSettle(windowId: windowId, residual: residual, duration: duration)
    }

    private func sendWheelMouse(_ button: UInt8, row: Int16, col: Int16, mods: UInt8) {
        encoder.send(.mouse(row: row, column: col, button: button, modifiers: mods, eventType: MOUSE_PRESS, clickCount: 1))
    }


    package override func magnify(with event: NSEvent) {
        // Dropped during a live resize (see mouseDown): font-size changes mid-resize
        // would invalidate the committed grid the crop is presenting.
        guard !inLiveResize else { return }
        switch event.phase {
        case .began:
            magnifyAccumulator = 0
        default:
            break
        }

        magnifyAccumulator += event.magnification

        while magnifyAccumulator >= magnifyStepThreshold {
            magnifyAccumulator -= magnifyStepThreshold
            encoder.send(.fontSizeAdjust(direction: fontSizeIncrease))
        }

        while magnifyAccumulator <= -magnifyStepThreshold {
            magnifyAccumulator += magnifyStepThreshold
            encoder.send(.fontSizeAdjust(direction: fontSizeDecrease))
        }

        if event.phase == .ended || event.phase == .cancelled {
            magnifyAccumulator = 0
        }
    }
}
