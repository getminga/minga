import CoreGraphics

/// Pure accumulator for smooth trackpad scrolling.
///
/// Converts AppKit's signed deltas to whole cells while retaining sub-cell motion.
///
/// This struct is intentionally free of NSEvent and encoder dependencies
/// so the accumulation logic can be unit tested.
package struct ScrollAccumulator {
    /// Fractional vertical pixel offset within the current top line.
    /// Always in range [0, cellHeight). The Metal renderer uses this to
    /// shift content by a sub-line amount.
    package var pixelOffsetY: CGFloat = 0

    /// Fractional horizontal pixel offset within the current left column.
    /// Positive = content shifted left, negative = content shifted right.
    package var pixelOffsetX: CGFloat = 0

    package enum VerticalEvent: Equatable {
        case scrollDown
        case scrollUp
    }

    package init() {}

    /// Reset both accumulators (call at the start of a new gesture).
    package mutating func reset() {
        pixelOffsetY = 0
        pixelOffsetX = 0
    }

    /// Accumulate a vertical pixel delta from a trackpad event.
    ///
    /// `deltaY` follows AppKit convention: positive = scroll up (content moves down).
    /// Returns an array of discrete scroll events to send to the BEAM.
    package mutating func accumulateVertical(deltaY: CGFloat, cellHeight: CGFloat) -> [VerticalEvent] {
        guard cellHeight > 0 else { return [] }

        // scrollingDeltaY is positive when scrolling up (content down),
        // but pixelOffsetY is positive when content shifts up (scrolling down).
        pixelOffsetY -= deltaY

        var events: [VerticalEvent] = []

        while pixelOffsetY >= cellHeight {
            events.append(.scrollDown)
            pixelOffsetY -= cellHeight
        }
        while pixelOffsetY < 0 {
            events.append(.scrollUp)
            pixelOffsetY += cellHeight
        }

        return events
    }

    /// Counts wire rows from the accepted resident target, not the displayed
    /// viewport. Outward motion at its edge must not accumulate as reversal debt.
    mutating func accumulateBoundedVertical(deltaY: CGFloat, cellHeight: CGFloat, before: Int, after: Int) -> Int16 {
        let offset = pixelOffsetY - deltaY
        let bounded = min(max(offset, -CGFloat(before) * cellHeight), CGFloat(after) * cellHeight)
        let rows = floor(bounded / cellHeight)
        let wire = Int16(clamping: Int(rows))
        pixelOffsetY = rows == CGFloat(wire) ? bounded - rows * cellHeight : 0
        return wire
    }

    /// AppKit positive X moves the content right; positive viewport motion moves it left.
    /// Keep only the accepted sub-cell residual at a viewport edge or after i16 saturation.
    package mutating func accumulateHorizontal(
        deltaX: CGFloat, cellWidth: CGFloat, left: Int = Int(UInt16.max), right: Int = Int(UInt16.max)
    ) -> Int16 {
        guard cellWidth > 0 else { return 0 }
        let offset = pixelOffsetX - deltaX
        let columns = offset / cellWidth
        guard columns > -CGFloat(left) else {
            snapHorizontal()
            return Int16(clamping: -left)
        }
        guard columns < CGFloat(right) else {
            snapHorizontal()
            return Int16(clamping: right)
        }
        let wholeColumns = Int(columns)
        pixelOffsetX = offset - CGFloat(wholeColumns) * cellWidth
        return Int16(clamping: wholeColumns)
    }

    package mutating func snapHorizontal() {
        pixelOffsetX = 0
    }

    /// Drop the vertical remainder when the owning presentation or its bounds no longer allow it.
    package mutating func snapVertical() {
        pixelOffsetY = 0
    }
}

/// The endpoint and latest sequence of the accepted pan input for one pane.
package struct HorizontalScrollPrediction {
    package let left: Int
    package let inputSeq: UInt32

    package init(left: Int, inputSeq: UInt32) {
        self.left = left
        self.inputSeq = inputSeq
    }

    package func columns(from committedLeft: UInt16) -> Int {
        left - Int(committedLeft)
    }
}
