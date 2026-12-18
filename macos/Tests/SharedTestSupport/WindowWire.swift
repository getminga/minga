import Foundation
import MingaProtocol

/// Encodes an editor window as the BEAM sends it (`docs/GUI_PROTOCOL.md`: `gui_window_content` 0x80, and the `gui_resident_semantics` 0xA9 a resident window carries), so tests and previews deliver every window they show to the shared Rust core as wire bytes instead of handing Swift a value the core never saw.
///
/// `content(_:)` and `semantics(_:)` are the ways in: each encodes the value, decodes the bytes through the Swift decoder and stops with the differing fields unless the decoded value is the one it was given. So a converted test still checks exactly the window it built, and the core reads the same bytes Swift decoded.
enum WindowWire {
    /// A value the wire cannot carry as built: its bytes decode to another value, or not at all.
    struct Mismatch: Error, CustomStringConvertible {
        let windowId: UInt16
        let differences: [String]

        var description: String {
            "window \(windowId) does not survive the wire: " + differences.joined(separator: "; ")
        }
    }

    /// The bytes of `content` and the window the Swift decoder reads from them, which is checked to equal `content`.
    static func content(_ content: GUIWindowContent) -> (bytes: Data, decoded: GUIWindowContent) {
        do {
            return try roundTrip(content)
        } catch {
            preconditionFailure("\(error)")
        }
    }

    /// As `content(_:)`, throwing the mismatch instead of stopping.
    static func roundTrip(_ content: GUIWindowContent) throws -> (bytes: Data, decoded: GUIWindowContent) {
        let bytes = encode(content)
        let decoded: GUIWindowContent
        do {
            let frame = try decodeFrame(from: bytes)
            guard frame.commands.count == 1, case .guiWindowContent(let value) = frame.commands[0].command else {
                throw Mismatch(windowId: content.windowId, differences: ["the bytes decode to \(frame.commands.count) commands"])
            }
            decoded = value
        } catch let mismatch as Mismatch {
            throw mismatch
        } catch {
            throw Mismatch(windowId: content.windowId, differences: ["the bytes do not decode: \(error)"])
        }
        let differences = differences(content, decoded)
        guard differences.isEmpty else { throw Mismatch(windowId: content.windowId, differences: differences) }
        return (bytes, decoded)
    }

    /// The fields in which two windows differ, empty when they are the same window. A window's render identity and its store's operation counters describe the instance, not the window, so they are not compared.
    static func differences(_ lhs: GUIWindowContent, _ rhs: GUIWindowContent) -> [String] {
        var differences: [String] = []
        func check<Value: Equatable>(_ name: String, _ left: Value, _ right: Value) {
            if left != right { differences.append("\(name): \(left) != \(right)") }
        }
        check("windowId", lhs.windowId, rhs.windowId)
        check("fullRefresh", lhs.fullRefresh, rhs.fullRefresh)
        check("contentEpoch", lhs.contentEpoch, rhs.contentEpoch)
        check("cursorVisible", lhs.cursorVisible, rhs.cursorVisible)
        check("cursorRow", lhs.cursorRow, rhs.cursorRow)
        check("cursorCol", lhs.cursorCol, rhs.cursorCol)
        check("cursorShape", lhs.cursorShape, rhs.cursorShape)
        check("scrollLeft", lhs.scrollLeft, rhs.scrollLeft)
        check("rowStore.mode", lhs.rowStore.mode, rhs.rowStore.mode)
        check("rows", allRows(lhs), allRows(rhs))
        check("selection", lhs.selection, rhs.selection)
        check("searchMatches", lhs.searchMatches, rhs.searchMatches)
        check("diagnosticUnderlines", lhs.diagnosticUnderlines, rhs.diagnosticUnderlines)
        check("documentHighlights", lhs.documentHighlights, rhs.documentHighlights)
        check("lineAnnotations", lhs.lineAnnotations, rhs.lineAnnotations)
        check("paneGeometry", lhs.paneGeometry, rhs.paneGeometry)
        check("cursorline", lhs.cursorline, rhs.cursorline)
        check("scrollPresentation", lhs.scrollPresentation, rhs.scrollPresentation)
        check("hiddenRows", lhs.hiddenRows, rhs.hiddenRows)
        check("fileIdentity", lhs.fileIdentity, rhs.fileIdentity)
        check("fileIcon", lhs.fileIcon, rhs.fileIcon)
        check("reviewSource", lhs.reviewSource, rhs.reviewSource)
        check("mingaCursor", lhs.mingaCursor, rhs.mingaCursor)
        check("mingaCursors", lhs.mingaCursors, rhs.mingaCursors)
        check("accessibilityLabel", lhs.accessibilityLabel, rhs.accessibilityLabel)
        check("accessibilityGeneration", lhs.accessibilityGeneration, rhs.accessibilityGeneration)
        check("accessibilityCursor", lhs.accessibilityCursor, rhs.accessibilityCursor)
        check("accessibilitySelectionRanges", lhs.accessibilitySelectionRanges, rhs.accessibilitySelectionRanges)
        check("rowsUpdate", lhs.rowsUpdate, rhs.rowsUpdate)
        check("sourceLineShifts", lhs.sourceLineShifts, rhs.sourceLineShifts)
        check("residentAnchorRank", lhs.residentAnchorRank, rhs.residentAnchorRank)
        check("resourceWeight", lhs.resourceWeight, rhs.resourceWeight)
        return differences
    }

    private static func allRows(_ content: GUIWindowContent) -> [GUIVisualRow] {
        content.rowStore.rows(in: 0..<content.rowStore.count).rows
    }

    /// The bytes of `update` and the semantics the Swift decoder reads from them, which are checked to equal `update`.
    static func semantics(_ update: GUIResidentSemanticsUpdate) -> (bytes: Data, decoded: GUIResidentSemanticsUpdate) {
        let bytes = encode(update)
        do {
            let frame = try decodeFrame(from: bytes)
            guard frame.commands.count == 1, case .guiResidentSemantics(let decoded) = frame.commands[0].command else {
                preconditionFailure("\(Mismatch(windowId: update.windowId, differences: ["the semantics bytes decode to \(frame.commands.count) commands"]))")
            }
            precondition(decoded == update, "\(Mismatch(windowId: update.windowId, differences: ["semantics: \(update) != \(decoded)"]))")
            return (bytes, decoded)
        } catch {
            preconditionFailure("\(Mismatch(windowId: update.windowId, differences: ["the semantics bytes do not decode: \(error)"]))")
        }
    }

    // MARK: - Encoding

    /// `gui_window_content` for `content`: `opcode(1) + payload_len(4) + section_count(1) + sections`, each section `id(1) + len(4) + body`. A section is written only when the window holds what it carries, as the BEAM omits empty overlays.
    static func encode(_ content: GUIWindowContent) -> Data {
        var sections: [(UInt8, Data)] = []
        sections.append((0x01, header(content)))
        sections.append((0x02, rows(allRows(content))))
        if let selection = content.selection {
            var body = Data([selection.type.rawValue])
            for value in [selection.startRow, selection.startCol, selection.endRow, selection.endCol] { appendU16(value, to: &body) }
            sections.append((0x03, body))
        }
        if !content.searchMatches.isEmpty {
            var body = Data()
            appendU16(UInt16(content.searchMatches.count), to: &body)
            for match in content.searchMatches {
                for value in [match.row, match.startCol, match.endCol] { appendU16(value, to: &body) }
                body.append(match.isCurrent ? 1 : 0)
            }
            sections.append((0x04, body))
        }
        if !content.diagnosticUnderlines.isEmpty {
            var body = Data()
            appendU16(UInt16(content.diagnosticUnderlines.count), to: &body)
            for underline in content.diagnosticUnderlines {
                for value in [underline.startRow, underline.startCol, underline.endRow, underline.endCol] { appendU16(value, to: &body) }
                body.append(underline.severity.rawValue)
            }
            sections.append((0x05, body))
        }
        if !content.documentHighlights.isEmpty {
            var body = Data()
            appendU16(UInt16(content.documentHighlights.count), to: &body)
            for highlight in content.documentHighlights {
                for value in [highlight.startRow, highlight.startCol, highlight.endRow, highlight.endCol] { appendU16(value, to: &body) }
                body.append(highlight.kind.rawValue)
            }
            sections.append((0x06, body))
        }
        if !content.lineAnnotations.isEmpty {
            var body = Data()
            appendU16(UInt16(content.lineAnnotations.count), to: &body)
            for annotation in content.lineAnnotations {
                appendU16(annotation.row, to: &body)
                body.append(annotation.kind.rawValue)
                appendU24(annotation.fg, to: &body)
                appendU24(annotation.bg, to: &body)
                appendString16(annotation.text, to: &body)
            }
            sections.append((0x07, body))
        }
        if let geometry = content.paneGeometry { sections.append((0x08, paneGeometry(geometry))) }
        if let cursorline = content.cursorline {
            var body = Data()
            appendU16(cursorline.row, to: &body)
            appendU24(cursorline.bg, to: &body)
            sections.append((0x09, body))
        }
        if let presentation = content.scrollPresentation { sections.append((0x0A, scrollPresentation(presentation))) }
        if content.accessibilityGeneration != 0 || !content.accessibilityLabel.isEmpty
            || content.accessibilityCursor != nil || !content.accessibilitySelectionRanges.isEmpty {
            sections.append((0x0C, accessibility(content)))
        }
        if !content.hiddenRows.isEmpty {
            var body = Data()
            let ranges = content.hiddenRows.storeRanges
            appendU32(UInt32(ranges.count), to: &body)
            for range in ranges {
                appendU32(UInt32(range.lowerBound), to: &body)
                appendU32(UInt32(range.count), to: &body)
            }
            sections.append((0x0D, body))
        }
        if let identity = content.fileIdentity {
            var body = Data([(identity.isFocused ? 1 : 0) | (identity.isModified ? 2 : 0) | (identity.showsLabel ? 4 : 0)])
            for text in [identity.basename, identity.directory, identity.qualifier] { appendString16(text, to: &body) }
            sections.append((0x0E, body))
        }
        if let source = content.reviewSource {
            var body = Data()
            appendU32(source.ordinal, to: &body)
            appendU32(source.total, to: &body)
            appendString16(source.path, to: &body)
            sections.append((0x0F, body))
        }
        if let primary = content.mingaCursors.first {
            sections.append((0x11, mingaCursor(primary)))
            let extra = content.mingaCursors.dropFirst()
            if !extra.isEmpty {
                var body = Data()
                appendU16(UInt16(extra.count), to: &body)
                for cursor in extra { body.append(mingaCursor(cursor)) }
                sections.append((0x12, body))
            }
        }
        if let icon = content.fileIcon {
            var body = Data()
            appendString8(icon.icon, to: &body)
            appendU24(icon.color, to: &body)
            sections.append((0x13, body))
        }

        var payload = Data([UInt8(sections.count)])
        for (id, body) in sections {
            payload.append(id)
            appendU32(UInt32(body.count), to: &payload)
            payload.append(body)
        }
        var data = Data([OP_GUI_WINDOW_CONTENT])
        appendU32(UInt32(payload.count), to: &data)
        data.append(payload)
        return data
    }

    /// `gui_resident_semantics`: `opcode(1) + payload_len(4)`, the header, the flags (cursor eligible 0x01, cursorline 0x02, selection 0x04, diagnostics replaced 0x08 or by ranges 0x40, annotations replaced 0x10 or by ranges 0x20), the cursor and what the flags name, the guides, the diagnostics and the annotations.
    static func encode(_ update: GUIResidentSemanticsUpdate) -> Data {
        var body = Data([update.version, update.mode])
        appendU16(update.windowId, to: &body)
        for value in [update.contentEpoch, update.baseRevision, update.revision, update.targetRowRevision, update.rowCount] {
            appendU32(value, to: &body)
        }
        appendU64(update.firstRowId, to: &body)
        appendU64(update.lastRowId, to: &body)
        var flags: UInt8 = 0
        if update.cursor.eligible { flags |= 0x01 }
        if update.cursorline != nil { flags |= 0x02 }
        if update.selection != nil { flags |= 0x04 }
        switch update.diagnostics {
        case .retain: break
        case .replace: flags |= 0x08
        case .replaceRanges: flags |= 0x40
        }
        switch update.annotations {
        case .retain: break
        case .replace: flags |= 0x10
        case .replaceRanges: flags |= 0x20
        }
        body.append(flags)
        appendU32(update.cursor.row, to: &body)
        appendU16(update.cursor.col, to: &body)
        if let cursorline = update.cursorline {
            appendU32(cursorline.row, to: &body)
            appendU24(cursorline.bg, to: &body)
        }
        if let selection = update.selection {
            body.append(selection.type.rawValue)
            appendU32(selection.startRow, to: &body)
            appendU16(selection.startCol, to: &body)
            appendU32(selection.endRow, to: &body)
            appendU16(selection.endCol, to: &body)
        }
        body.append(update.tabWidth)
        appendU16(update.activeGuideCol, to: &body)
        appendU16(UInt16(update.guideCols.count), to: &body)
        for col in update.guideCols { appendU16(col, to: &body) }
        appendU16(UInt16(update.rowSplices.count), to: &body)
        for splice in update.rowSplices {
            for value in [splice.start, splice.deleteCount, splice.insertCount] { appendU32(value, to: &body) }
        }
        appendU16(UInt16(update.guideReplacements.count), to: &body)
        for replacement in update.guideReplacements {
            appendU32(replacement.start, to: &body)
            appendU32(replacement.end, to: &body)
            appendU32(UInt32(replacement.runs.count), to: &body)
            for run in replacement.runs {
                appendU32(run.start, to: &body)
                appendU32(run.end, to: &body)
                appendU16(run.level, to: &body)
            }
        }
        func appendDiagnostics(_ diagnostics: [GUIResidentDiagnostic]) {
            appendU32(UInt32(diagnostics.count), to: &body)
            for diagnostic in diagnostics {
                appendU32(diagnostic.startRow, to: &body)
                appendU16(diagnostic.startCol, to: &body)
                appendU32(diagnostic.endRow, to: &body)
                appendU16(diagnostic.endCol, to: &body)
                body.append(diagnostic.severity.rawValue)
            }
        }
        switch update.diagnostics {
        case .retain: break
        case .replace(let diagnostics): appendDiagnostics(diagnostics)
        case .replaceRanges(let replacements):
            appendU16(UInt16(replacements.count), to: &body)
            for replacement in replacements {
                appendU32(replacement.start, to: &body)
                appendU32(replacement.end, to: &body)
                appendDiagnostics(replacement.diagnostics)
            }
        }
        func appendAnnotations(_ annotations: [GUIResidentAnnotation]) {
            appendU32(UInt32(annotations.count), to: &body)
            for annotation in annotations {
                appendU32(annotation.row, to: &body)
                body.append(annotation.kind.rawValue)
                appendU24(annotation.fg, to: &body)
                appendU24(annotation.bg, to: &body)
                appendString16(annotation.text, to: &body)
            }
        }
        switch update.annotations {
        case .retain: break
        case .replace(let annotations): appendAnnotations(annotations)
        case .replaceRanges(let replacements):
            appendU16(UInt16(replacements.count), to: &body)
            for replacement in replacements {
                appendU32(replacement.start, to: &body)
                appendU32(replacement.end, to: &body)
                appendAnnotations(replacement.annotations)
            }
        }
        var data = Data([OP_GUI_RESIDENT_SEMANTICS])
        appendU32(UInt32(body.count), to: &data)
        data.append(body)
        return data
    }

    /// Section 0x01: `window_id(2) + flags(1) + cursor_row(2) + cursor_col(2) + cursor_shape(1) + scroll_left(2) + content_epoch(4)`; the flags are full refresh 0x01, cursor visible 0x02, resident 0x04 and resident wrapped 0x08.
    private static func header(_ content: GUIWindowContent) -> Data {
        var flags: UInt8 = 0
        if content.fullRefresh { flags |= 0x01 }
        if content.cursorVisible { flags |= 0x02 }
        switch content.rowStore.mode {
        case .windowed: break
        case .resident: flags |= 0x04
        case .residentWrapped: flags |= 0x08
        }
        var body = Data()
        appendU16(content.windowId, to: &body)
        body.append(flags)
        appendU16(content.cursorRow, to: &body)
        appendU16(content.cursorCol, to: &body)
        body.append(content.cursorShape.rawValue)
        appendU16(content.scrollLeft, to: &body)
        appendU32(content.contentEpoch, to: &body)
        return body
    }

    /// Section 0x02: `row_count(4)`, then per row `type(1) + row_id(8) + buf_line(4) + content_hash(4) + source_lines(4) + text_len(4) + text`, its spans and its inline objects.
    private static func rows(_ rows: [GUIVisualRow]) -> Data {
        var body = Data()
        appendU32(UInt32(rows.count), to: &body)
        for row in rows {
            body.append(row.rowType.rawValue)
            appendU64(row.rowId, to: &body)
            appendU32(row.bufLine, to: &body)
            appendU32(row.contentHash, to: &body)
            let sourceLines: UInt32 = if case .foldStart(let lines) = row.kind { lines } else { UInt32(row.sourceLineCount) }
            appendU32(sourceLines, to: &body)
            let text = Data(row.text.utf8)
            appendU32(UInt32(text.count), to: &body)
            body.append(text)
            appendU16(UInt16(row.spans.count), to: &body)
            for span in row.spans {
                appendU16(span.startCol, to: &body)
                appendU16(span.endCol, to: &body)
                appendU24(span.fg, to: &body)
                appendU24(span.bg, to: &body)
                body.append(contentsOf: [span.attrs, span.fontWeight, span.fontId])
            }
            appendU16(UInt16(row.inlineObjects.count), to: &body)
            for object in row.inlineObjects {
                appendU16(object.startCol, to: &body)
                appendU16(object.endCol, to: &body)
                body.append(object.kind.rawValue)
                appendU32(object.objectId, to: &body)
                appendString16(object.label, to: &body)
                appendString16(object.accessibilityLabel, to: &body)
            }
        }
        return body
    }

    /// Section 0x08: the window, five cell rects, the viewport summary, the gutter metrics and the hit regions.
    private static func paneGeometry(_ geometry: GUIPaneGeometry) -> Data {
        var body = Data()
        appendU16(geometry.windowId, to: &body)
        for rect in [geometry.totalRect, geometry.contentRect, geometry.textRect, geometry.gutterRect, geometry.clipRect] {
            appendRect(rect, to: &body)
        }
        let viewport = geometry.viewport
        appendU32(viewport.top, to: &body)
        appendU16(viewport.left, to: &body)
        appendU16(viewport.rows, to: &body)
        appendU16(viewport.cols, to: &body)
        appendU32(viewport.totalLines, to: &body)
        appendU32(viewport.visualRowOffset, to: &body)
        appendU32(viewport.totalVisualRows, to: &body)
        appendU16(geometry.gutterMetrics.lineNumberWidth, to: &body)
        appendU16(geometry.gutterMetrics.signColWidth, to: &body)
        body.append(UInt8(geometry.hitRegions.count))
        for region in geometry.hitRegions {
            body.append(region.kind.rawValue)
            appendRect(region.rect, to: &body)
            appendU16(region.windowId, to: &body)
        }
        return body
    }

    /// Section 0x0A: the 69-byte scroll presentation; its flags are reset required 0x01, wrapped 0x02 and horizontal pan 0x04.
    private static func scrollPresentation(_ presentation: GUIScrollPresentation) -> Data {
        var body = Data()
        appendU16(presentation.windowId, to: &body)
        var flags: UInt8 = 0
        if presentation.resetRequired { flags |= 0x01 }
        if presentation.isWrapped { flags |= 0x02 }
        if presentation.canPanHorizontally { flags |= 0x04 }
        body.append(flags)
        appendU32(presentation.anchorTop, to: &body)
        appendU16(presentation.anchorLeft, to: &body)
        appendU16(presentation.anchorVisualRowOffset, to: &body)
        for value in [
            presentation.visibleStartLine, presentation.visibleEndLine, presentation.overscanStartLine,
            presentation.overscanEndLine, presentation.contentEpoch, presentation.layoutGeneration,
            presentation.scrollSeq, presentation.horizontalPanAck,
        ] {
            appendU32(value, to: &body)
        }
        appendU16(presentation.horizontalPanLimit, to: &body)
        appendU32(presentation.scrollAck, to: &body)
        appendU64(presentation.authoritativeScrollSeq, to: &body)
        appendU32(presentation.foldGeneration, to: &body)
        appendU64(presentation.bufferSequence, to: &body)
        return body
    }

    /// Section 0x0C: `generation(8) + cursor_row(2) + cursor_utf16(4) + range_count(2) + ranges + label(string16)`; no cursor is row 0xFFFF and offset 0xFFFFFFFF.
    private static func accessibility(_ content: GUIWindowContent) -> Data {
        var body = Data()
        appendU64(content.accessibilityGeneration, to: &body)
        appendU16(content.accessibilityCursor?.row ?? UInt16.max, to: &body)
        appendU32(content.accessibilityCursor?.utf16 ?? UInt32.max, to: &body)
        appendU16(UInt16(content.accessibilitySelectionRanges.count), to: &body)
        for range in content.accessibilitySelectionRanges {
            appendU16(range.row, to: &body)
            appendU32(range.startUTF16, to: &body)
            appendU32(range.endUTF16, to: &body)
        }
        appendString16(content.accessibilityLabel, to: &body)
        return body
    }

    /// One task cursor: `row_id(8) + column(4) + label_column(4) + title + target + label`, each a string16.
    private static func mingaCursor(_ cursor: GUIMingaCursor) -> Data {
        var body = Data()
        appendU64(cursor.rowID, to: &body)
        appendU32(cursor.column, to: &body)
        appendU32(cursor.labelColumn, to: &body)
        for text in [cursor.title, cursor.target, cursor.label] { appendString16(text, to: &body) }
        return body
    }

    private static func appendRect(_ rect: GUICellRect, to data: inout Data) {
        for value in [rect.row, rect.col, rect.width, rect.height] { appendU16(value, to: &data) }
    }

    private static func appendString8(_ text: String, to data: inout Data) {
        let bytes = Data(text.utf8)
        data.append(UInt8(bytes.count))
        data.append(bytes)
    }

    private static func appendString16(_ text: String, to data: inout Data) {
        let bytes = Data(text.utf8)
        appendU16(UInt16(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func appendU16(_ value: UInt16, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private static func appendU24(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: [UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    private static func appendU32(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private static func appendU64(_ value: UInt64, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}
