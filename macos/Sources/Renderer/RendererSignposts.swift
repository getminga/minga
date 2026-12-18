import MingaProtocol
import MingaRustCore

/// Deterministic row work recorded at the renderer boundary.
package struct RendererRowSlice: Sendable {
    /// Visible ranks of `rows`.
    package let visibleRanks: Range<Int>
    package let rows: [RenderRow]
    /// Store index of each row in `rows`; rows a closed fold hides are skipped.
    package let rowIndices: [Int]
    /// Visible rank of the committed origin.
    package let originRank: Int
    package let overscanBeforeRows: Int
    /// Rows read from the core for this slice.
    package var rowsVisited: Int { rows.count }
}

/// Shared instrumentation and test seam for bounded renderer row preparation.
package enum RendererSignposts {
    package static let configuredOverscanRows = 2

    /// Selects only visible rows plus fixed visual-row overscan.
    package static func visibleSlice(
        for window: CommittedWindow,
        fallbackVisibleRows: Int,
        overscanRows: Int = configuredOverscanRows
    ) -> RendererRowSlice {
        let prepared = RenderRowPreparation.prepare(
            window: window,
            fallbackVisibleRows: fallbackVisibleRows,
            overscanRows: overscanRows
        )
        return rowSlice(for: prepared)
    }

    /// Adapts shared preparation output for gutter and atlas range consumers without reading the core again.
    package static func rowSlice(for prepared: RenderPreparationResult) -> RendererRowSlice {
        RendererRowSlice(
            visibleRanks: prepared.visibleRanks,
            rows: prepared.rows,
            rowIndices: prepared.commands.map { Int($0.rowIndex) },
            originRank: prepared.originRank,
            overscanBeforeRows: prepared.overscanBeforeRows
        )
    }

    /// Records visible-range traversal.
    package static func recordVisibleSlice(_ slice: RendererRowSlice, in metrics: inout FrameMetrics) {
        metrics.editorRowsVisited += slice.rowsVisited
    }

    /// Counts overlay records the renderer's decoration passes traverse.
    package static func decorationCount(for window: CommittedWindow) -> Int {
        RenderRowPreparation.decorationCount(window: window)
    }
}
