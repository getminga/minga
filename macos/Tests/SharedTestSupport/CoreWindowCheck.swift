import Foundation
import MingaProtocol
import MingaRustCore

/// Checks that the shared Rust core reads an encoded editor window as the window a test built: the core is the editor's only implementation, so a window's bytes are right when the core's projection of them is the window.
///
/// Where the core's reading legitimately differs from the built value, the check says why rather than bending either side:
/// - A row's text: the core holds checked UTF-8 and the built row a `String`, compared byte for byte.
/// - Accessibility: a label that is not UTF-8 reads with U+FFFD from the core, so only a label the core read without one is compared; a window with no accessibility section holds none in the core.
/// - Pane labels: the core keeps text it cannot read as UTF-8 with U+FFFD, and a review source path as the BEAM's bytes, so the path is compared as its UTF-8.
enum CoreWindowCheck {
    /// The fields in which the core's reading of `bytes` (the `gui_window_content` of `content`) differs from `content`, empty when it reads the window that was built. The window goes to a core of its own in a keyframe with a complete theme, the fonts its spans name, and for a wrapped resident window the semantics keyframe a transaction carries with it.
    static func differences(_ content: GUIWindowContent, bytes: Data, theme: Data) -> [String] {
        guard let projection = projection(of: content, bytes: bytes, theme: theme) else {
            return ["the core did not apply window \(content.windowId)"]
        }
        return differences(content, projection)
    }

    /// The core's projection of `content` from its bytes, committed alone in a keyframe as `differences(_:bytes:theme:)` commits it, or nil when the core does not apply it.
    static func projection(of content: GUIWindowContent, bytes: Data, theme: Data) -> MingaWindowProjection? {
        committing(content, bytes: bytes, theme: theme).projection
    }

    /// What the core sent back for the keyframe `projection(of:bytes:theme:)` feeds it, as hex, so a test that expected the window can say why the core refused it.
    static func reply(to content: GUIWindowContent, bytes: Data, theme: Data) -> String {
        committing(content, bytes: bytes, theme: theme).reply.map { $0.map { String(format: "%02x", $0) }.joined() }.joined(separator: " ")
    }

    private static func committing(_ content: GUIWindowContent, bytes: Data, theme: Data) -> (projection: MingaWindowProjection?, reply: [Data]) {
        var payload = Data([OP_BEGIN_FRAME])
        appendU32(1, to: &payload)
        appendU32(0, to: &payload)
        appendU32(1, to: &payload)
        payload.append(theme)
        let fonts = Set(content.rows.flatMap { $0.spans.map(\.fontId) }).subtracting([0])
        for font in fonts.sorted() {
            payload.append(contentsOf: [OP_REGISTER_FONT, font, 0, 4])
            payload.append(contentsOf: Array("Menlo".utf8.prefix(4)))
        }
        payload.append(bytes)
        if content.rowStoreMode == .residentWrapped { payload.append(hydration(for: content)) }
        payload.append(OP_COMMIT_FRAME)
        appendU32(1, to: &payload)
        appendU32(0, to: &payload)
        var packet = Data()
        appendU32(UInt32(payload.count), to: &packet)
        packet.append(payload)

        var core = MingaCoreSession()
        guard core.feedData(packet).framesCommitted == 1 else { return (nil, core.drainOutbound()) }
        return (MingaWindowProjection(snapshot: core.editorSnapshot(), windowID: content.windowId), core.drainOutbound())
    }

    /// The fields in which the core's `projection` of a window differs from `content`.
    static func differences(_ content: GUIWindowContent, _ projection: MingaWindowProjection) -> [String] {
        var differences: [String] = []
        func check<Value: Equatable>(_ name: String, _ core: Value, _ built: Value) {
            if core != built { differences.append("\(name): core \(core) != built \(built)") }
        }
        let mode: UInt8 = switch content.rowStoreMode {
        case .windowed: 0
        case .resident: 1
        case .residentWrapped: 2
        }
        check("mode", projection.mode.rawValue, mode)
        check("contentEpoch", projection.contentEpoch, content.contentEpoch)
        check("cursor", [projection.cursorRow, projection.cursorCol], [content.cursorRow, content.cursorCol])
        check("cursorVisible", projection.cursorVisible, content.cursorVisible)
        check("cursorShape", projection.cursorShape, content.cursorShape.rawValue)
        check("scrollLeft", projection.scrollLeft, content.scrollLeft)
        differences += rowDifferences(content.rows, hidden: content.hiddenRows.storeRanges, projection)
        check("selection", projection.selection.map { [UInt16($0.type), $0.startRow, $0.startCol, $0.endRow, $0.endCol] },
              content.selection.map { [UInt16($0.type.rawValue), $0.startRow, $0.startCol, $0.endRow, $0.endCol] })
        check("cursorline", projection.cursorline.map { "\($0.row) \($0.rgb)" }, content.cursorline.map { "\($0.row) \($0.bg)" })
        check("searchMatches", projection.searchMatches.map { [$0.startRow, $0.startCol, $0.endCol, UInt16($0.kind)] },
              content.searchMatches.map { [$0.row, $0.startCol, $0.endCol, $0.isCurrent ? 1 : 0] })
        check("diagnostics", projection.diagnostics.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.kind)] },
              content.diagnosticUnderlines.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.severity.rawValue)] })
        check("documentHighlights", projection.documentHighlights.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.kind)] },
              content.documentHighlights.map { [$0.startRow, $0.startCol, $0.endRow, $0.endCol, UInt16($0.kind.rawValue)] })
        check("annotations", projection.annotations.map { "\($0.row) \($0.kind) \($0.fg) \($0.bg) \($0.text)" },
              content.lineAnnotations.map { "\($0.row) \($0.kind.rawValue) \($0.fg) \($0.bg) \($0.text)" })
        check("geometry", projection.geometry.map { geometry in
            [geometry.totalRect, geometry.contentRect, geometry.textRect, geometry.gutterRect, geometry.clipRect].map { "\($0.row) \($0.col) \($0.width) \($0.height)" }
                + ["\(geometry.viewportTop) \(geometry.viewportLeft) \(geometry.viewportRows) \(geometry.viewportCols) \(geometry.viewportTotalLines) \(geometry.viewportVisualRowOffset) \(geometry.viewportTotalVisualRows)",
                   "\(geometry.lineNumberWidth) \(geometry.signColWidth) \(geometry.hitRegions.count)"]
        }, content.paneGeometry.map { pane in
            [pane.totalRect, pane.contentRect, pane.textRect, pane.gutterRect, pane.clipRect].map { "\($0.row) \($0.col) \($0.width) \($0.height)" }
                + ["\(pane.viewport.top) \(pane.viewport.left) \(pane.viewport.rows) \(pane.viewport.cols) \(pane.viewport.totalLines) \(pane.viewport.visualRowOffset) \(pane.viewport.totalVisualRows)",
                   "\(pane.gutterMetrics.lineNumberWidth) \(pane.gutterMetrics.signColWidth) \(pane.hitRegions.count)"]
        })
        check("scrollPresentation", projection.scrollPresentation.map {
            [UInt64($0.flags), UInt64($0.anchorTop), UInt64($0.anchorLeft), UInt64($0.anchorVisualRowOffset), UInt64($0.visibleStartLine), UInt64($0.visibleEndLine),
             UInt64($0.overscanStartLine), UInt64($0.overscanEndLine), UInt64($0.contentEpoch), UInt64($0.layoutGeneration), UInt64($0.scrollSeq),
             UInt64($0.horizontalPanAck), UInt64($0.horizontalPanLimit), UInt64($0.scrollAck), UInt64($0.authoritativeScrollSeq), UInt64($0.foldGeneration), $0.bufferSequence]
        }, content.scrollPresentation.map {
            [UInt64(($0.resetRequired ? 1 : 0) | ($0.isWrapped ? 2 : 0) | ($0.canPanHorizontally ? 4 : 0)), UInt64($0.anchorTop), UInt64($0.anchorLeft), UInt64($0.anchorVisualRowOffset),
             UInt64($0.visibleStartLine), UInt64($0.visibleEndLine), UInt64($0.overscanStartLine), UInt64($0.overscanEndLine), UInt64($0.contentEpoch), UInt64($0.layoutGeneration),
             UInt64($0.scrollSeq), UInt64($0.horizontalPanAck), UInt64($0.horizontalPanLimit), UInt64($0.scrollAck), UInt64($0.authoritativeScrollSeq), UInt64($0.foldGeneration), $0.bufferSequence]
        })
        let pane = projection.paneChrome
        check("task cursors", (pane?.taskCursors ?? []).map { "\($0.rowID) \($0.column) \($0.labelColumn) \($0.title) \($0.label) \(String(decoding: $0.target, as: UTF8.self))" },
              content.mingaCursors.map { "\($0.rowID) \($0.column) \($0.labelColumn) \($0.title) \($0.label) \($0.target)" })
        check("fileIdentity", pane?.fileIdentity.map { "\($0.basename) \($0.directory) \($0.qualifier) \($0.flags)" },
              content.fileIdentity.map { "\($0.basename) \($0.directory) \($0.qualifier) \(($0.isFocused ? 1 : 0) | ($0.isModified ? 2 : 0) | ($0.showsLabel ? 4 : 0))" })
        check("fileIcon", pane?.fileIcon.map { "\($0.icon) \($0.rgb)" }, content.fileIcon.map { "\($0.icon) \($0.color)" })
        check("reviewSource", pane?.reviewSource.map { "\($0.ordinal) \($0.total) \(String(decoding: $0.path, as: UTF8.self))" },
              content.reviewSource.map { "\($0.ordinal) \($0.total) \($0.path)" })
        check("accessibilityGeneration", pane?.accessibilityGeneration ?? 0, content.accessibilityGeneration)
        if !(pane?.accessibility?.label ?? "").contains("\u{FFFD}") {
            check("accessibilityLabel", pane?.accessibility?.label ?? "", content.accessibilityLabel)
        }
        check("accessibilityRanges", (pane?.accessibility?.ranges ?? []).map { [UInt32($0.row), $0.startUTF16, $0.endUTF16] },
              content.accessibilitySelectionRanges.map { [UInt32($0.row), $0.startUTF16, $0.endUTF16] })
        check("accessibilityCursor", pane?.accessibleCursor.map { "\($0.row) \($0.utf16)" }, content.accessibilityCursor.map { "\($0.row) \($0.utf16)" })
        return differences
    }

    /// The ways the core's rows and hidden rows differ from `rows` and `hidden`: each row's identity, kind, line as sent, content hash, bytes, spans and inline objects.
    /// `sourceNumbered` compares each row's line with the core's own numbering, for rows a test numbered by source line after deltas the core applied; otherwise with the line the row was sent with.
    static func rowDifferences(_ rows: [GUIVisualRow], hidden: [Range<Int>], _ projection: MingaWindowProjection, sourceNumbered: Bool = false) -> [String] {
        var differences: [String] = []
        if projection.rowCount != rows.count { differences.append("rowCount: core \(projection.rowCount) != built \(rows.count)") }
        if projection.hiddenRows.storeRanges != hidden { differences.append("hiddenRows: core \(projection.hiddenRows.storeRanges) != built \(hidden)") }
        for (index, built) in rows.enumerated() {
            guard let row = projection.row(at: index) else {
                differences.append("row \(index): missing in the core")
                break
            }
            // A resident store numbers its rows by source line itself, so `bufLine` is the core's and `sentBufLine` the wire's; a row the core kept across a splice keeps the line it was sent with.
            let core = "\(row.rowID) \(row.rowType) \(sourceNumbered ? row.bufLine : row.sentBufLine) \(row.contentHash) \(row.sourceLineCount)"
            let expected = "\(built.rowId) \(built.rowType.rawValue) \(built.bufLine) \(built.contentHash) \(built.sourceLineCount)"
            if core != expected { differences.append("row \(index): core \(core) != built \(expected)") }
            var expectedText = built.text
            let sameText = expectedText.withUTF8 { expectedBytes in
                row.withText { coreBytes in
                    guard coreBytes.count == expectedBytes.count else { return false }
                    guard let coreStart = coreBytes.baseAddress, let expectedStart = expectedBytes.baseAddress else { return coreBytes.isEmpty }
                    return memcmp(coreStart, expectedStart, coreBytes.count) == 0
                }
            }
            if !sameText { differences.append("row \(index) text: core \(row.text) != built \(built.text)") }
            let spans = row.spans.map { [UInt32($0.startCol), UInt32($0.endCol), $0.fg, $0.bg, UInt32($0.attrs), UInt32($0.fontWeight), UInt32($0.fontID)] }
            let builtSpans = built.spans.map { [UInt32($0.startCol), UInt32($0.endCol), $0.fg, $0.bg, UInt32($0.attrs), UInt32($0.fontWeight), UInt32($0.fontId)] }
            if spans != builtSpans { differences.append("row \(index) spans: core \(spans) != built \(builtSpans)") }
            let objects = row.inlineObjects.map { "\($0.startCol) \($0.endCol) \($0.kind) \($0.objectID) \($0.label) \($0.accessibilityLabel)" }
            let builtObjects = built.inlineObjects.map { "\($0.startCol) \($0.endCol) \($0.kind.rawValue) \($0.objectId) \($0.label) \($0.accessibilityLabel)" }
            if objects != builtObjects { differences.append("row \(index) inline objects: core \(objects) != built \(builtObjects)") }
        }
        // The row headers read in bulk place every shown row as reading the rows one by one does.
        let ranks = 0..<projection.presentationRowCount
        let headers = projection.presentedRowHeaders(visibleRanks: ranks).map { "\($0.storeIndex) \($0.line) \($0.rowID) \($0.contentHash) \($0.rowType) \($0.sourceLines)" }
        let presented = projection.presentedRows(visibleRanks: ranks).rows.map {
            "\($0.storeIndex) \($0.bufLine) \($0.rowID) \($0.contentHash) \($0.rowType) \(projection.snapshot.withRow(windowID: projection.windowID, index: $0.storeIndex) { view, _ in view.sourceLines } ?? 0)"
        }
        if headers != presented {
            let first = zip(headers, presented).first { $0 != $1 }
            differences.append("row headers: \(headers.count) read in bulk, \(presented.count) one by one; first difference \(first.map { "\($0) != \($1)" } ?? "in length")")
        }
        return differences
    }

    /// The `gui_resident_semantics` keyframe a wrapped resident window needs in the same transaction: no cursor, no diagnostics or annotations, and one guide run over every row.
    static func hydration(for content: GUIWindowContent) -> Data {
        hydration(
            windowId: content.windowId, contentEpoch: content.contentEpoch, rowCount: UInt32(content.rows.count),
            firstRowId: content.rows.first?.rowId ?? 0, lastRowId: content.rows.last?.rowId ?? 0
        )
    }

    /// The plain semantics keyframe for a wrapped resident window of `rowCount` rows from `firstRowId` to `lastRowId`.
    static func hydration(windowId: UInt16, contentEpoch: UInt32, rowCount: UInt32, firstRowId: UInt64, lastRowId: UInt64) -> Data {
        var body = Data([1, 0])
        appendU16(windowId, to: &body)
        appendU32(contentEpoch, to: &body)
        appendU32(0, to: &body)
        appendU32(1, to: &body)
        appendU32(1, to: &body)
        let count = rowCount
        appendU32(count, to: &body)
        appendU64(firstRowId, to: &body)
        appendU64(lastRowId, to: &body)
        body.append(0x18)
        appendU32(0, to: &body)
        appendU16(0, to: &body)
        body.append(2)
        appendU16(0xFFFF, to: &body)
        appendU16(0, to: &body)
        appendU16(0, to: &body)
        appendU16(1, to: &body)
        appendU32(0, to: &body)
        appendU32(count, to: &body)
        appendU32(count > 0 ? 1 : 0, to: &body)
        if count > 0 {
            appendU32(0, to: &body)
            appendU32(count, to: &body)
            appendU16(0, to: &body)
        }
        appendU32(0, to: &body)
        appendU32(0, to: &body)
        var data = Data([OP_GUI_RESIDENT_SEMANTICS])
        appendU32(UInt32(body.count), to: &data)
        data.append(body)
        return data
    }

    private static func appendU16(_ value: UInt16, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private static func appendU32(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private static func appendU64(_ value: UInt64, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}
