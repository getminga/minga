/// Per-frame render metrics collected at the CoreText/Metal render boundary.
///
/// These counters are reset at the start of each frame and emitted through os_signpost so Instruments can show whether a frame reused cached textures or spent time rasterizing and uploading new atlas content.
package struct FrameMetrics: Equatable {
    package var bufferRowsRasterized: Int = 0
    package var bufferRowsReused: Int = 0
    package var otherTexturesRasterized: Int = 0
    package var otherTexturesReused: Int = 0
    package var textureUploads: Int = 0
    package var textureUploadBytes: Int = 0
    package var atlasNewKeys: Int = 0
    package var atlasHashChanges: Int = 0
    package var atlasEvictions: Int = 0
    /// Rows visited by visible editor preparation.
    package var editorRowsVisited: Int = 0
    /// Decoration records visited by overlay preparation, reported separately.
    package var decorationsVisited: Int = 0

    package init(
        bufferRowsRasterized: Int = 0,
        bufferRowsReused: Int = 0,
        otherTexturesRasterized: Int = 0,
        otherTexturesReused: Int = 0,
        textureUploads: Int = 0,
        textureUploadBytes: Int = 0,
        atlasNewKeys: Int = 0,
        atlasHashChanges: Int = 0,
        atlasEvictions: Int = 0,
        editorRowsVisited: Int = 0,
        decorationsVisited: Int = 0
    ) {
        self.bufferRowsRasterized = bufferRowsRasterized
        self.bufferRowsReused = bufferRowsReused
        self.otherTexturesRasterized = otherTexturesRasterized
        self.otherTexturesReused = otherTexturesReused
        self.textureUploads = textureUploads
        self.textureUploadBytes = textureUploadBytes
        self.atlasNewKeys = atlasNewKeys
        self.atlasHashChanges = atlasHashChanges
        self.atlasEvictions = atlasEvictions
        self.editorRowsVisited = editorRowsVisited
        self.decorationsVisited = decorationsVisited
    }

    /// Reset all counters for a new frame.
    package mutating func reset() {
        bufferRowsRasterized = 0
        bufferRowsReused = 0
        otherTexturesRasterized = 0
        otherTexturesReused = 0
        textureUploads = 0
        textureUploadBytes = 0
        atlasNewKeys = 0
        atlasHashChanges = 0
        atlasEvictions = 0
        editorRowsVisited = 0
        decorationsVisited = 0
    }

    /// Record an atlas miss reason against the appropriate per-frame counter.
    mutating func recordMiss(_ reason: MissReason) {
        switch reason {
        case .newKey:
            atlasNewKeys += 1
        case .hashChanged:
            atlasHashChanges += 1
        case .evicted(_):
            atlasEvictions += 1
        }
    }
}
