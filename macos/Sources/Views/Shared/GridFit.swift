/// The authoritative row-fit and initial grid-dimension calculation (ADR-0001).
///
/// Both `EditorNSView` (resize, font change, reconnect) and `MingaApp` (startup
/// seed before the view exists) call these functions so there is exactly one
/// formula: content pixels divided by the spaced cell height, floored once.

import Foundation

/// Pure geometry helpers for grid sizing. Caseless enum to prevent instantiation.
public enum GridFit {
    /// Rows that fit in the given pixel height at the given cell height and line
    /// spacing. This is the single source of truth consumed by `sendReady`,
    /// `setFrameSize`, font updates, and the startup seed.
    ///
    /// - Parameters:
    ///   - height: Available content height in points.
    ///   - cellHeight: Height of one monospaced cell in points.
    ///   - lineSpacing: Multiplier applied to cell height at draw time (clamped >= 1).
    /// - Returns: Row count, minimum 1.
    nonisolated public static func rowsThatFit(height: CGFloat, cellHeight: CGFloat, lineSpacing: Float = 1.0) -> UInt16 {
        let spacedCellHeight = cellHeight * CGFloat(max(lineSpacing, 1.0))
        guard spacedCellHeight > 0 else { return 1 }
        return UInt16(max(floor(height / spacedCellHeight), 1))
    }

    /// Columns that fit in the given pixel width at the given cell width, after
    /// subtracting any gutter padding.
    ///
    /// - Parameters:
    ///   - width: Available content width in points.
    ///   - cellWidth: Width of one monospaced cell in points.
    ///   - gutterPadding: Points reserved for the gutter (0 when no gutter).
    /// - Returns: Column count, minimum 1.
    nonisolated public static func colsThatFit(width: CGFloat, cellWidth: CGFloat, gutterPadding: CGFloat = 0) -> UInt16 {
        guard cellWidth > 0 else { return 1 }
        return UInt16(max((width - gutterPadding) / cellWidth, 1))
    }

    /// Columns at the end of every editor pane's text area that `insetPoints` of drawn
    /// margin covers: the margin in points over the cell width, rounded up, so text
    /// wrapped that many columns short of the pane's edge always ends inside the pane.
    /// The frontend reports it with the grid; the BEAM subtracts it from each pane's
    /// text width and does no pixel math of its own (ADR-0001).
    ///
    /// - Parameters:
    ///   - insetPoints: Points the frontend draws beside the gutter in every pane.
    ///   - cellWidth: Width of one monospaced cell in points.
    /// - Returns: Column count, 0 without a margin or a usable cell width, at most 255.
    nonisolated public static func textInsetColumns(insetPoints: CGFloat, cellWidth: CGFloat) -> UInt8 {
        guard cellWidth > 0, insetPoints > 0 else { return 0 }
        return UInt8(min(ceil(insetPoints / cellWidth), 255))
    }
}
