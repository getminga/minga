import MingaUI
import Dispatch
import Metal
import QuartzCore
import AppKit
import os.log
import os.signpost
import MingaProtocol
import MingaRustCore

extension CoreTextMetalRenderer {
    package func setCursorAnimateConfigEnabled(_ enabled: Bool) {
        cursorAnimateConfigEnabled = enabled
        refreshCursorAnimateEnabled()
    }

    /// Updates the Reduce Motion override for cursor animation.
    package func setCursorAnimationReduceMotionDisabled(_ disabled: Bool) {
        cursorAnimationReduceMotionDisabled = disabled
        refreshCursorAnimateEnabled()
    }

    private func refreshCursorAnimateEnabled() {
        cursorAnimateEnabled = cursorAnimateConfigEnabled && !cursorAnimationReduceMotionDisabled
        guard !cursorAnimateEnabled else { return }
        snapCursorAnimationToTarget()
    }

    /// A new committed left edge changes the coordinate origin, not the caret target.
    func rebaseCursorAnimation(scrollX: Float, windowId: UInt16?) {
        if hasCursorAnimationPosition, targetCursorWindowId == windowId {
            let delta = scrollX - cursorAnimationScrollX
            currentCursorX -= delta
            startCursorX -= delta
            targetCursorX -= delta
        }
        cursorAnimationScrollX = scrollX
    }

    /// The cursor to draw. While a fold moves the cursor's window, the cursor rides its row instead: it is drawn at once and the animation waits at that place, so no second motion starts and none follows when the fold lands.
    func presentedCursor(for resolvedCursor: RenderCursor?, ridesFoldMotion: Bool, teleportLineThresholdPx: Float) -> RenderCursor? {
        guard ridesFoldMotion, let resolvedCursor else {
            return animatedCursor(for: resolvedCursor, teleportLineThresholdPx: teleportLineThresholdPx)
        }
        snapCursorAnimation(to: resolvedCursor)
        return resolvedCursor
    }

    package func animatedCursor(for resolvedCursor: RenderCursor?, teleportLineThresholdPx: Float) -> RenderCursor? {
        guard let resolvedCursor else {
            cursorAnimating = false
            hasCursorAnimationPosition = false
            return nil
        }

        guard cursorAnimateEnabled else {
            snapCursorAnimation(to: resolvedCursor)
            return resolvedCursor
        }

        if !hasCursorAnimationPosition {
            snapCursorAnimation(to: resolvedCursor)
            return resolvedCursor
        }

        if cursorTargetChanged(resolvedCursor) {
            updateCursorAnimation()
            startCursorAnimation(to: resolvedCursor, teleportLineThresholdPx: teleportLineThresholdPx)
        }

        return updateCursorAnimation() ?? resolvedCursor
    }

    private func cursorTargetChanged(_ cursor: RenderCursor) -> Bool {
        abs(targetCursorX - cursor.x) > 0.001 || abs(targetCursorY - cursor.y) > 0.001 || targetCursorShape != cursor.shape || targetCursorWindowId != cursor.windowId || !hasCursorAnimationPosition
    }

    private func startCursorAnimation(to cursor: RenderCursor, teleportLineThresholdPx: Float) {
        let distanceY = abs(cursor.y - currentCursorY)
        guard distanceY <= teleportLineThresholdPx else {
            snapCursorAnimation(to: cursor)
            return
        }

        startCursorX = currentCursorX
        startCursorY = currentCursorY
        targetCursorX = cursor.x
        targetCursorY = cursor.y
        targetCursorShape = cursor.shape
        targetCursorWindowId = cursor.windowId
        cursorAnimationStartTime = CACurrentMediaTime()
        cursorAnimating = true
        cursorAnimationGeneration &+= 1
    }

    @discardableResult
    package func updateCursorAnimation(now: CFTimeInterval = CACurrentMediaTime()) -> RenderCursor? {
        guard hasCursorAnimationPosition else { return nil }
        guard cursorAnimating else {
            currentCursorX = targetCursorX
            currentCursorY = targetCursorY
            return RenderCursor(x: currentCursorX, y: currentCursorY, shape: targetCursorShape, windowId: targetCursorWindowId)
        }

        let progress = CoreTextMetalRenderer.cursorAnimationProgress(now: now, startTime: cursorAnimationStartTime, duration: cursorAnimationDuration)
        currentCursorX = CoreTextMetalRenderer.lerp(startCursorX, targetCursorX, progress)
        currentCursorY = CoreTextMetalRenderer.lerp(startCursorY, targetCursorY, progress)

        if progress >= 1.0 {
            cursorAnimating = false
            currentCursorX = targetCursorX
            currentCursorY = targetCursorY
        }

        return RenderCursor(x: currentCursorX, y: currentCursorY, shape: targetCursorShape, windowId: targetCursorWindowId)
    }

    package nonisolated static func cursorAnimationProgress(now: CFTimeInterval, startTime: CFTimeInterval, duration: CFTimeInterval) -> Float {
        guard duration > 0 else { return 1.0 }
        return min(max(Float((now - startTime) / duration), 0.0), 1.0)
    }

    nonisolated static func lerp(_ start: Float, _ end: Float, _ progress: Float) -> Float {
        start + (end - start) * progress
    }


    package nonisolated static func interpolateCursor(start: RenderCursor, target: RenderCursor, progress: Float) -> RenderCursor {
        let clamped = min(max(progress, 0.0), 1.0)
        return RenderCursor(x: lerp(start.x, target.x, clamped), y: lerp(start.y, target.y, clamped), shape: target.shape, windowId: target.windowId)
    }

    private func snapCursorAnimationToTarget() {
        guard hasCursorAnimationPosition else { return }
        currentCursorX = targetCursorX
        currentCursorY = targetCursorY
        cursorAnimating = false
    }

    private func snapCursorAnimation(to cursor: RenderCursor) {
        hasCursorAnimationPosition = true
        currentCursorX = cursor.x
        currentCursorY = cursor.y
        startCursorX = cursor.x
        startCursorY = cursor.y
        targetCursorX = cursor.x
        targetCursorY = cursor.y
        targetCursorShape = cursor.shape
        targetCursorWindowId = cursor.windowId
        cursorAnimating = false
    }

    /// Resolve the cursor position in the same coordinate system as the text renderer.
    /// Cursor authority lives in the active presented window surface. There is no legacy `FrameState` fallback because drawing a cursor from a different semantic source would recreate the #2999 split-brain presentation bug.
    package nonisolated static func resolveCursor(
        preparedSurfaces: [PreparedPresentedSurface],
        activeWindowId: UInt16? = nil,
        cellW: Float,
        displayCellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        metadata: EditorSnapshotMetadata = .empty,
        frameCols: UInt16 = 0,
        frameRows: UInt16 = 0,
        viewportSizePx: CGSize = .zero
    ) -> RenderCursor? {
        let surfaces = preparedSurfaces.map(\.surface)
        let orderedSurfaces: [PresentedWindowSurface]
        if let activeWindowId,
           let activeSurface = surfaces.first(where: { $0.windowId == activeWindowId }) {
            orderedSurfaces = [activeSurface]
        } else {
            let activeSurfaces = surfaces.filter(\.renderGutter.isActive).sorted {
                let leftPriority = semanticCursorPriority(windowId: $0.windowId)
                let rightPriority = semanticCursorPriority(windowId: $1.windowId)
                return leftPriority == rightPriority ? $0.windowId < $1.windowId : leftPriority < rightPriority
            }
            orderedSurfaces = activeSurfaces.isEmpty ? surfaces.sorted { $0.windowId < $1.windowId } : activeSurfaces
        }

        for surface in orderedSurfaces {
            guard let prepared = preparedSurfaces.first(where: { $0.windowId == surface.windowId }) else { continue }
            let surfaceBoundsPt = CoreTextMetalRenderer.paneContentBoundsPt(
                surface: surface,
                frameCols: frameCols,
                frameRows: frameRows,
                metadata: metadata,
                cellW: cellW,
                displayCellH: displayCellH,
                viewportSizePx: viewportSizePx,
                scale: scale
            )
            let surfaceOriginY = Float(surfaceBoundsPt.contentFrame.minY) * scale
            if let semantics = surface.residentSemantics {
                let cursor = semantics.cursor
                // The cursor names a store index. It shows only on a selected row that no fold hides.
                let localCol = Int(cursor.col) - Int(surface.content.scrollLeft)
                guard cursor.eligible,
                      let rank = surface.content.hiddenRows.visibleRank(ofStoreIndex: Int(cursor.row)),
                      prepared.prepared.visibleRanks.contains(rank) else { continue }
                let presentationRow = rank - prepared.slice.originRank
                let contentColOffset = Float(surface.paneGeometry.textRect.col) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
                let x = contentColOffset + Float(localCol) * cellW * scale
                let y = viewportLocalRowY(
                    localRow: presentationRow,
                    origin: surfaceOriginY,
                    cellHeight: displayCellH,
                    scale: scale
                )
                return RenderCursor(x: x, y: y, shape: surface.content.cursorShape, windowId: surface.windowId)
            }
            guard surface.content.cursorVisible else { continue }
            let content = surface.content
            let contentColOffset = Float(surface.paneGeometry.textRect.col) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
            let x = contentColOffset + Float(resolvedSemanticCursorCol(content)) * cellW * scale - Float(content.scrollLeft) * cellW * scale
            let y = viewportLocalRowY(localRow: Int(content.cursorRow), origin: surfaceOriginY, cellHeight: displayCellH, scale: scale)
            return RenderCursor(x: x, y: y, shape: content.cursorShape, windowId: surface.windowId)
        }
        return nil
    }

    package nonisolated static func resolveCursor(
        surfaces: [PresentedWindowSurface],
        activeWindowId: UInt16? = nil,
        cellW: Float,
        displayCellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        metadata: EditorSnapshotMetadata = .empty,
        frameCols: UInt16 = 0,
        frameRows: UInt16 = 0,
        viewportSizePx: CGSize = .zero
    ) -> RenderCursor? {
        let orderedSurfaces: [PresentedWindowSurface]
        if let activeWindowId,
           let activeSurface = surfaces.first(where: { $0.windowId == activeWindowId }) {
            orderedSurfaces = [activeSurface]
        } else {
            let activeSurfaces = surfaces.filter(\.renderGutter.isActive).sorted {
                let leftPriority = semanticCursorPriority(windowId: $0.windowId)
                let rightPriority = semanticCursorPriority(windowId: $1.windowId)
                return leftPriority == rightPriority ? $0.windowId < $1.windowId : leftPriority < rightPriority
            }
            orderedSurfaces = activeSurfaces.isEmpty ? surfaces.sorted { $0.windowId < $1.windowId } : activeSurfaces
        }

        for surface in orderedSurfaces where surface.content.cursorVisible {
            let surfaceBoundsPt = CoreTextMetalRenderer.paneContentBoundsPt(
                surface: surface,
                frameCols: frameCols,
                frameRows: frameRows,
                metadata: metadata,
                cellW: cellW,
                displayCellH: displayCellH,
                viewportSizePx: viewportSizePx,
                scale: scale
            )
            let content = surface.content
            let textCol = surface.paneGeometry.textRect.col
            let contentColOffset = Float(textCol) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
            let hScrollPx = Float(content.scrollLeft) * cellW * scale
            let cursorCol = resolvedSemanticCursorCol(content)
            let x = contentColOffset + Float(cursorCol) * cellW * scale - hScrollPx
            let y = viewportLocalRowY(
                localRow: Int(content.cursorRow),
                origin: Float(surfaceBoundsPt.contentFrame.minY) * scale,
                cellHeight: displayCellH,
                scale: scale
            )
            return RenderCursor(x: x, y: y, shape: content.cursorShape, windowId: surface.windowId)
        }
        return nil
    }

    package nonisolated static func semanticCursorPriority(windowId: UInt16) -> Int {
        windowId == 65_534 ? 0 : 1
    }

    /// Converts the semantic cursor column into the rendered column for the active cursor shape.
    /// Insert-mode beam cursors use the insertion point exactly. Normal-mode block cursors render over a character cell, so an end-of-line insertion point must draw over the final rendered character instead of the next empty cell.
    package nonisolated static func resolvedSemanticCursorCol(_ content: CommittedWindow) -> UInt16 {
        guard content.cursorShape == .block else { return content.cursorCol }
        // The cursor row counts visible rows from the presentation origin; the lookup converts it to a store index.
        guard let row = content.row(atPresentationRow: Int(content.cursorRow)) else { return content.cursorCol }

        let width = displayWidth(row.text)
        guard width > 0, Int(content.cursorCol) >= width else { return content.cursorCol }
        return UInt16(width - 1)
    }

    /// Snap device-pixel coordinates so cursor edges stay crisp while logical cell width remains fractional.
    nonisolated static func snapToPixel(_ value: Float) -> Float {
        round(value)
    }
}
