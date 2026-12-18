import Foundation
import MingaProtocol

/// Encodes an editor window and every update to it as the BEAM sends them (`docs/GUI_PROTOCOL.md`: `gui_window_content` 0x80, the overlay, viewport and rows deltas 0xA0 to 0xA2, and the `gui_resident_semantics` 0xA9 a resident window carries), so tests and previews deliver every window they show to the shared Rust core as wire bytes instead of handing Swift a value the core never saw.
///
/// `content(_:)`, `semantics(_:)`, `rowsDelta(_:viewport:)`, `overlayDelta(_:)` and `gutter(_:)` are the ways in. A whole window's bytes are checked against the core (`CoreWindowCheck`), the editor's only implementation; an update's bytes are checked to decode, through the Swift decoder, to the update that was built, until that decoder goes.
enum WindowWire {
    /// A value the wire cannot carry as built: its bytes decode to another value, or not at all.
    struct Mismatch: Error, CustomStringConvertible {
        let windowId: UInt16
        let differences: [String]

        var description: String {
            "window \(windowId) does not survive the wire: " + differences.joined(separator: "; ")
        }
    }

    /// The bytes of `content` and the window the Swift decoder reads from them. Whether the bytes carry the window is the core's to say: `CoreWindowCheck` reads them through a core of its own.
    static func content(_ content: GUIWindowContent) -> (bytes: Data, decoded: GUIWindowContent) {
        let bytes = encode(content)
        guard case .guiWindowContent(let decoded) = decodeOne(bytes, windowId: content.windowId) else {
            preconditionFailure("\(Mismatch(windowId: content.windowId, differences: ["the bytes decode to another command"]))")
        }
        return (bytes, decoded)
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

    /// The bytes of a row or viewport delta (`gui_window_rows_delta` 0xA2 or `gui_window_viewport_delta` 0xA1) and the delta the Swift decoder reads from them, which is checked to equal `delta`.
    static func rowsDelta(_ delta: GUIWindowRowsDelta, viewport: Bool) -> (bytes: Data, decoded: GUIWindowRowsDelta) {
        let bytes = encode(delta, viewport: viewport)
        let command = decodeOne(bytes, windowId: delta.windowId)
        let decoded: GUIWindowRowsDelta
        switch command {
        case .guiWindowRowsDelta(let value) where !viewport: decoded = value
        case .guiWindowViewportDelta(let value) where viewport: decoded = value
        default: preconditionFailure("\(Mismatch(windowId: delta.windowId, differences: ["the delta bytes decode to \(command)"]))")
        }
        precondition(decoded == delta, "\(Mismatch(windowId: delta.windowId, differences: ["delta: \(delta) != \(decoded)"]))")
        return (bytes, decoded)
    }

    /// The bytes of an overlay delta (`gui_window_overlay_delta` 0xA0) and the delta the Swift decoder reads from them, which is checked to equal `delta`.
    static func overlayDelta(_ delta: GUIWindowOverlayDelta) -> (bytes: Data, decoded: GUIWindowOverlayDelta) {
        let bytes = encode(delta)
        guard case .guiWindowOverlayDelta(let decoded) = decodeOne(bytes, windowId: delta.windowId) else {
            preconditionFailure("\(Mismatch(windowId: delta.windowId, differences: ["the overlay delta bytes decode to another command"]))")
        }
        precondition(decoded == delta, "\(Mismatch(windowId: delta.windowId, differences: ["overlay delta: \(delta) != \(decoded)"]))")
        return (bytes, decoded)
    }

    /// The one command `bytes` decode to, stopping when they do not decode to exactly one.
    private static func decodeOne(_ bytes: Data, windowId: UInt16) -> RenderCommand {
        do {
            let frame = try decodeFrame(from: bytes)
            guard frame.commands.count == 1 else {
                preconditionFailure("\(Mismatch(windowId: windowId, differences: ["the bytes decode to \(frame.commands.count) commands"]))")
            }
            return frame.commands[0].command
        } catch {
            preconditionFailure("\(Mismatch(windowId: windowId, differences: ["the bytes do not decode: \(error)"]))")
        }
    }

    /// `gui_gutter` as the BEAM encodes `update`: dense entries, or a resident identity with its overrides or a retain, and the overview and review marks it carries.
    static func gutter(_ update: Wire.WindowGutterUpdate) -> Data {
        var sections: [(UInt8, Data)] = []
        var window = Data()
        appendU16(update.windowId, to: &window)
        appendU16(update.contentRow, to: &window)
        appendU16(update.contentCol, to: &window)
        appendU16(update.contentHeight, to: &window)
        window.append(update.isActive ? 1 : 0)
        appendU16(update.contentWidth, to: &window)
        sections.append((0x01, window))
        var config = Data()
        appendU32(update.cursorLine, to: &config)
        config.append(contentsOf: [update.lineNumberStyle.rawValue, update.lineNumberWidth, update.signColWidth])
        sections.append((0x02, config))
        func entries(_ list: [Wire.GutterEntry]) -> Data {
            var body = Data()
            appendU16(UInt16(list.count), to: &body)
            for entry in list {
                appendU32(entry.bufLine, to: &body)
                body.append(contentsOf: [entry.displayType.rawValue, entry.signType.rawValue])
                appendU32(entry.foldEndLine ?? .max, to: &body)
                if entry.signType == .annotation {
                    let text = Data(entry.signText.utf8)
                    body.append(contentsOf: [UInt8((entry.signFg >> 16) & 0xFF), UInt8((entry.signFg >> 8) & 0xFF), UInt8(entry.signFg & 0xFF), UInt8(text.count)])
                    body.append(text)
                }
            }
            return body
        }
        func residentHeader(_ identity: Wire.ResidentGutterIdentity, retain: Bool) -> Data {
            var body = Data()
            appendU32(identity.contentEpoch, to: &body)
            appendU32(identity.lineCount, to: &body)
            body.append(retain ? 1 : 0)
            return body
        }
        switch update.entryUpdate {
        case .replace(let replacement):
            if let identity = replacement.residentIdentity {
                sections.append((0x04, residentHeader(identity, retain: false)))
                sections.append((0x05, entries(replacement.residentOverrides ?? [])))
            } else {
                sections.append((0x03, entries(Array(replacement))))
            }
        case .retainResident(let identity):
            sections.append((0x04, residentHeader(identity, retain: true)))
        }
        if let message = update.cursorDiagnostic {
            let bytes = Data(message.utf8)
            var body = Data()
            appendU16(UInt16(bytes.count), to: &body)
            body.append(bytes)
            sections.append((0x09, body))
        }
        switch update.diagnosticOverviewUpdate {
        case .replace(let overview):
            var header = Data()
            appendU64(overview.revision, to: &header)
            header.append(0)
            sections.append((0x0A, header))
            var marks = Data()
            appendU16(UInt16(overview.marks.count), to: &marks)
            for mark in overview.marks {
                appendU32(mark.line, to: &marks)
                marks.append(mark.severity.rawValue)
            }
            sections.append((0x0B, marks))
        case .retain(let revision):
            var header = Data()
            appendU64(revision, to: &header)
            header.append(1)
            sections.append((0x0A, header))
        case nil:
            break
        }
        if !update.reviewMarks.isEmpty {
            var marks = Data()
            appendU16(UInt16(update.reviewMarks.count), to: &marks)
            for (rowID, mark) in update.reviewMarks.sorted(by: { $0.key < $1.key }) {
                appendU64(rowID, to: &marks)
                marks.append(mark.rawValue)
            }
            sections.append((0x0C, marks))
        }
        var data = Data([OP_GUI_GUTTER, UInt8(sections.count)])
        for (id, body) in sections {
            data.append(id)
            appendU16(UInt16(body.count), to: &data)
            data.append(body)
        }
        return data
    }

    // MARK: - Encoding

    /// `gui_window_content` for `content`: `opcode(1) + payload_len(4) + section_count(1) + sections`, each section `id(1) + len(4) + body`. A section is written only when the window holds what it carries, as the BEAM omits empty overlays.
    static func encode(_ content: GUIWindowContent) -> Data {
        var sections: [(UInt8, Data)] = []
        sections.append((0x01, header(content)))
        sections.append((0x02, rows(content.rows)))
        sections += overlaySections(Overlays(content))
        if !content.hiddenRows.isEmpty { sections.append((0x0D, hiddenRows(content.hiddenRows))) }
        if let identity = content.fileIdentity { sections.append((0x0E, fileIdentity(identity))) }
        if let source = content.reviewSource { sections.append((0x0F, reviewSource(source))) }
        sections += mingaCursorSections(content.mingaCursors)
        if let icon = content.fileIcon { sections.append((0x13, fileIcon(icon))) }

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
        switch content.rowStoreMode {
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
        for row in rows { body.append(self.row(row)) }
        return body
    }

    /// One complete row: `type(1) + row_id(8) + buf_line(4) + content_hash(4) + source_lines(4) + text_len(4) + text`, its spans and its inline objects.
    private static func row(_ row: GUIVisualRow) -> Data {
        var body = Data()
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

    /// `gui_window_rows_delta` (or `gui_window_viewport_delta` when `viewport`): `opcode(1) + section_count(1) + sections`, each section `id(1) + len(4) + body`. The header is `window_id(2) + content_epoch(4) + flags(1: cursor visible 0x01) + cursor_row(2) + cursor_col(2) + cursor_shape(1) + scroll_left(2)`; complete rows go in section 0x02 and row splices in 0x0B. An update section is written only when the delta carries one, because its absence keeps the window's value.
    static func encode(_ delta: GUIWindowRowsDelta, viewport: Bool) -> Data {
        var sections: [(UInt8, Data)] = []
        var header = Data()
        appendU16(delta.windowId, to: &header)
        appendU32(delta.contentEpoch, to: &header)
        header.append(delta.cursorVisible ? 0x01 : 0)
        appendU16(delta.cursorRow, to: &header)
        appendU16(delta.cursorCol, to: &header)
        header.append(delta.cursorShape.rawValue)
        appendU16(delta.scrollLeft, to: &header)
        sections.append((0x01, header))
        if let splices = delta.rowSplices, let base = delta.baseRowCount, let result = delta.resultRowCount {
            var body = Data()
            appendU32(base, to: &body)
            appendU32(result, to: &body)
            appendU32(UInt32(splices.count), to: &body)
            for splice in splices {
                appendU32(splice.startIndex, to: &body)
                appendU32(splice.deleteCount, to: &body)
                appendU32(UInt32(splice.insertEntries.count), to: &body)
                for entry in splice.insertEntries { body.append(deltaEntry(entry)) }
            }
            sections.append((0x0B, body))
        } else {
            var body = Data()
            appendU32(UInt32(delta.rows.count), to: &body)
            for entry in delta.rows { body.append(deltaEntry(entry)) }
            sections.append((0x02, body))
        }
        sections += overlaySections(Overlays(delta))
        if let hidden = delta.hiddenRows { sections.append((0x0D, hiddenRows(hidden))) }
        if let update = delta.fileIdentityUpdate { sections.append((0x0E, fileIdentity(update.identity))) }
        if let update = delta.reviewSourceUpdate { sections.append((0x0F, reviewSource(update.source))) }
        switch delta.mingaCursorUpdate {
        case nil: break
        case .clear?: sections.append((0x11, mingaCursor(nil)))
        case .set(let cursor)?: sections.append((0x11, mingaCursor(cursor)))
        case .setMany(let cursors)?: sections += mingaCursorSections(cursors, extrasAlways: true)
        }
        if let update = delta.fileIconUpdate { sections.append((0x13, fileIcon(update.fileIcon))) }

        var data = Data([viewport ? OP_GUI_WINDOW_VIEWPORT_DELTA : OP_GUI_WINDOW_ROWS_DELTA, UInt8(sections.count)])
        for (id, body) in sections {
            data.append(id)
            appendU32(UInt32(body.count), to: &data)
            data.append(body)
        }
        return data
    }

    /// `gui_window_overlay_delta`: `opcode(1) + window_id(2) + content_epoch(4) + flags(1) + cursor_row(2) + cursor_col(2) + cursor_shape(1)`, the cursorline when flag 0x02 is set, `accessibility_cursor_utf16(4)` (0xFFFFFFFF for none), and the document highlights when flag 0x04 is set; flag 0x01 is cursor visible.
    static func encode(_ delta: GUIWindowOverlayDelta) -> Data {
        var data = Data([OP_GUI_WINDOW_OVERLAY_DELTA])
        appendU16(delta.windowId, to: &data)
        appendU32(delta.contentEpoch, to: &data)
        var flags: UInt8 = delta.cursorVisible ? 0x01 : 0
        if delta.cursorline != nil { flags |= 0x02 }
        if !delta.documentHighlights.isEmpty { flags |= 0x04 }
        data.append(flags)
        appendU16(delta.cursorRow, to: &data)
        appendU16(delta.cursorCol, to: &data)
        data.append(delta.cursorShape.rawValue)
        if let cursorline = delta.cursorline {
            appendU16(cursorline.row, to: &data)
            appendU24(cursorline.bg, to: &data)
        }
        appendU32(delta.accessibilityCursorUTF16 ?? UInt32.max, to: &data)
        if !delta.documentHighlights.isEmpty { data.append(documentHighlights(delta.documentHighlights)) }
        return data
    }

    /// A row delta entry: `0` with `row_id(8) + content_hash(4)` for a reference, or `1` and the complete row.
    private static func deltaEntry(_ entry: GUIWindowRowDeltaEntry) -> Data {
        switch entry {
        case .reference(let rowId, let contentHash):
            var body = Data([0])
            appendU64(rowId, to: &body)
            appendU32(contentHash, to: &body)
            return body
        case .full(let row):
            return Data([1]) + self.row(row)
        }
    }

    /// The overlay fields a window and its row deltas share, each carried by the same section in both.
    private struct Overlays {
        var selection: GUISelectionOverlay?
        var searchMatches: [GUISearchMatch]
        var diagnosticUnderlines: [GUIDiagnosticUnderline]
        var documentHighlights: [GUIDocumentHighlight]
        var lineAnnotations: [GUILineAnnotation]
        var paneGeometry: GUIPaneGeometry?
        var cursorline: GUICursorline?
        var scrollPresentation: GUIScrollPresentation?
        var accessibilityLabel: String
        var accessibilityGeneration: UInt64
        var accessibilityCursor: GUIAccessibilityCursor?
        var accessibilitySelectionRanges: [GUIAccessibilityRange]

        init(_ content: GUIWindowContent) {
            selection = content.selection
            searchMatches = content.searchMatches
            diagnosticUnderlines = content.diagnosticUnderlines
            documentHighlights = content.documentHighlights
            lineAnnotations = content.lineAnnotations
            paneGeometry = content.paneGeometry
            cursorline = content.cursorline
            scrollPresentation = content.scrollPresentation
            accessibilityLabel = content.accessibilityLabel
            accessibilityGeneration = content.accessibilityGeneration
            accessibilityCursor = content.accessibilityCursor
            accessibilitySelectionRanges = content.accessibilitySelectionRanges
        }

        init(_ delta: GUIWindowRowsDelta) {
            selection = delta.selection
            searchMatches = delta.searchMatches
            diagnosticUnderlines = delta.diagnosticUnderlines
            documentHighlights = delta.documentHighlights
            lineAnnotations = delta.lineAnnotations
            paneGeometry = delta.paneGeometry
            cursorline = delta.cursorline
            scrollPresentation = delta.scrollPresentation
            accessibilityLabel = delta.accessibilityLabel
            accessibilityGeneration = delta.accessibilityGeneration
            accessibilityCursor = delta.accessibilityCursor
            accessibilitySelectionRanges = delta.accessibilitySelectionRanges
        }
    }

    /// Sections 0x03 to 0x0C for the overlays that are present, as the BEAM omits empty ones.
    private static func overlaySections(_ overlays: Overlays) -> [(UInt8, Data)] {
        var sections: [(UInt8, Data)] = []
        if let selection = overlays.selection {
            var body = Data([selection.type.rawValue])
            for value in [selection.startRow, selection.startCol, selection.endRow, selection.endCol] { appendU16(value, to: &body) }
            sections.append((0x03, body))
        }
        if !overlays.searchMatches.isEmpty {
            var body = Data()
            appendU16(UInt16(overlays.searchMatches.count), to: &body)
            for match in overlays.searchMatches {
                for value in [match.row, match.startCol, match.endCol] { appendU16(value, to: &body) }
                body.append(match.isCurrent ? 1 : 0)
            }
            sections.append((0x04, body))
        }
        if !overlays.diagnosticUnderlines.isEmpty {
            var body = Data()
            appendU16(UInt16(overlays.diagnosticUnderlines.count), to: &body)
            for underline in overlays.diagnosticUnderlines {
                for value in [underline.startRow, underline.startCol, underline.endRow, underline.endCol] { appendU16(value, to: &body) }
                body.append(underline.severity.rawValue)
            }
            sections.append((0x05, body))
        }
        if !overlays.documentHighlights.isEmpty { sections.append((0x06, documentHighlights(overlays.documentHighlights))) }
        if !overlays.lineAnnotations.isEmpty {
            var body = Data()
            appendU16(UInt16(overlays.lineAnnotations.count), to: &body)
            for annotation in overlays.lineAnnotations {
                appendU16(annotation.row, to: &body)
                body.append(annotation.kind.rawValue)
                appendU24(annotation.fg, to: &body)
                appendU24(annotation.bg, to: &body)
                appendString16(annotation.text, to: &body)
            }
            sections.append((0x07, body))
        }
        if let geometry = overlays.paneGeometry { sections.append((0x08, paneGeometry(geometry))) }
        if let cursorline = overlays.cursorline {
            var body = Data()
            appendU16(cursorline.row, to: &body)
            appendU24(cursorline.bg, to: &body)
            sections.append((0x09, body))
        }
        if let presentation = overlays.scrollPresentation { sections.append((0x0A, scrollPresentation(presentation))) }
        if overlays.accessibilityGeneration != 0 || !overlays.accessibilityLabel.isEmpty
            || overlays.accessibilityCursor != nil || !overlays.accessibilitySelectionRanges.isEmpty {
            sections.append((0x0C, accessibility(overlays)))
        }
        return sections
    }

    /// Document highlights: `count(2)`, then per highlight its four u16 bounds and its kind.
    private static func documentHighlights(_ highlights: [GUIDocumentHighlight]) -> Data {
        var body = Data()
        appendU16(UInt16(highlights.count), to: &body)
        for highlight in highlights {
            for value in [highlight.startRow, highlight.startCol, highlight.endRow, highlight.endCol] { appendU16(value, to: &body) }
            body.append(highlight.kind.rawValue)
        }
        return body
    }

    /// Section 0x0D: `range_count(4)`, then `start_row(4) + row_count(4)` per hidden range.
    private static func hiddenRows(_ hidden: HiddenRowRanges) -> Data {
        var body = Data()
        let ranges = hidden.storeRanges
        appendU32(UInt32(ranges.count), to: &body)
        for range in ranges {
            appendU32(UInt32(range.lowerBound), to: &body)
            appendU32(UInt32(range.count), to: &body)
        }
        return body
    }

    /// Section 0x0E: flags (focused 0x01, modified 0x02, shows label 0x04) and three string16s; all empty clears the identity.
    private static func fileIdentity(_ identity: GUIFileIdentity?) -> Data {
        guard let identity else { return Data([0, 0, 0, 0, 0, 0, 0]) }
        var body = Data([(identity.isFocused ? 1 : 0) | (identity.isModified ? 2 : 0) | (identity.showsLabel ? 4 : 0)])
        for text in [identity.basename, identity.directory, identity.qualifier] { appendString16(text, to: &body) }
        return body
    }

    /// Section 0x0F: `ordinal(4) + total(4) + path(string16)`; all zero clears the source.
    private static func reviewSource(_ source: GUIReviewSource?) -> Data {
        var body = Data()
        appendU32(source?.ordinal ?? 0, to: &body)
        appendU32(source?.total ?? 0, to: &body)
        appendString16(source?.path ?? "", to: &body)
        return body
    }

    /// Section 0x13: `icon(string8) + color(3)`; an empty icon with color 0 clears it.
    private static func fileIcon(_ icon: GUIFileIcon?) -> Data {
        var body = Data()
        appendString8(icon?.icon ?? "", to: &body)
        appendU24(icon?.color ?? 0, to: &body)
        return body
    }

    /// Sections 0x11 (the primary task cursor) and 0x12 (the others) for `cursors`, or none when there are none. A delta that sets several cursors always writes 0x12, which a single `.set` omits.
    private static func mingaCursorSections(_ cursors: [GUIMingaCursor], extrasAlways: Bool = false) -> [(UInt8, Data)] {
        guard let primary = cursors.first else { return [] }
        var sections: [(UInt8, Data)] = [(0x11, mingaCursor(primary))]
        let extra = cursors.dropFirst()
        if !extra.isEmpty || extrasAlways {
            var body = Data()
            appendU16(UInt16(extra.count), to: &body)
            for cursor in extra { body.append(mingaCursor(cursor)) }
            sections.append((0x12, body))
        }
        return sections
    }

    /// Section 0x0C: `generation(8) + cursor_row(2) + cursor_utf16(4) + range_count(2) + ranges + label(string16)`; no cursor is row 0xFFFF and offset 0xFFFFFFFF.
    private static func accessibility(_ overlays: Overlays) -> Data {
        var body = Data()
        appendU64(overlays.accessibilityGeneration, to: &body)
        appendU16(overlays.accessibilityCursor?.row ?? UInt16.max, to: &body)
        appendU32(overlays.accessibilityCursor?.utf16 ?? UInt32.max, to: &body)
        appendU16(UInt16(overlays.accessibilitySelectionRanges.count), to: &body)
        for range in overlays.accessibilitySelectionRanges {
            appendU16(range.row, to: &body)
            appendU32(range.startUTF16, to: &body)
            appendU32(range.endUTF16, to: &body)
        }
        appendString16(overlays.accessibilityLabel, to: &body)
        return body
    }

    /// One task cursor: `row_id(8) + column(4) + label_column(4) + title + target + label`, each a string16; all zero and empty clears the cursors.
    private static func mingaCursor(_ cursor: GUIMingaCursor?) -> Data {
        var body = Data()
        appendU64(cursor?.rowID ?? 0, to: &body)
        appendU32(cursor?.column ?? 0, to: &body)
        appendU32(cursor?.labelColumn ?? 0, to: &body)
        for text in [cursor?.title ?? "", cursor?.target ?? "", cursor?.label ?? ""] { appendString16(text, to: &body) }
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
