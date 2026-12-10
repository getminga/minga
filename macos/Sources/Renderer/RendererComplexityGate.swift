/// Deterministic native renderer work budgets used by CI tests.
package struct RendererComplexityMeasurement: Equatable {
    package let fullResets: Int
    package let chunksTouched: Int
    package let editorRowsVisited: Int
    package let visibleRows: Int
    /// Total configured overscan across both viewport edges.
    package let overscanRows: Int
    /// Explicitly separate from editor row traversal.
    package let decorationsVisited: Int

    package init(
        fullResets: Int,
        chunksTouched: Int,
        editorRowsVisited: Int,
        visibleRows: Int,
        overscanRows: Int,
        decorationsVisited: Int
    ) {
        self.fullResets = fullResets
        self.chunksTouched = chunksTouched
        self.editorRowsVisited = editorRowsVisited
        self.visibleRows = visibleRows
        self.overscanRows = overscanRows
        self.decorationsVisited = decorationsVisited
    }
}

/// Fail-closed comparator for operation counts; never uses elapsed time.
package enum RendererComplexityGate {
    package static func failures(_ measurement: RendererComplexityMeasurement) -> [String] {
        var failures: [String] = []
        if measurement.fullResets != 0 {
            failures.append("full resets \(measurement.fullResets) must equal 0")
        }
        if measurement.chunksTouched > 4 {
            failures.append("Swift chunks touched \(measurement.chunksTouched) exceeds 4")
        }
        let rowLimit = measurement.visibleRows + measurement.overscanRows
        if measurement.editorRowsVisited > rowLimit {
            failures.append("editor rows visited \(measurement.editorRowsVisited) exceeds \(rowLimit)")
        }
        return failures
    }
}
