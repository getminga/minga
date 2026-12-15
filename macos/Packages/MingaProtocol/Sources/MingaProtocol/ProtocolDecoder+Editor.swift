import Foundation

func decodeGUIGutterCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // Sectioned format: opcode(1) + section_count(1) + sections...
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let gutterSectionCount = Int(data[rest])
    var gutterPos = rest + 1

    var windowId: UInt16 = 0
    var contentRow: UInt16 = 0
    var contentCol: UInt16 = 0
    var contentHeight: UInt16 = 0
    var contentWidth: UInt16 = 0
    var isActive = false
    var cursorLine: UInt32 = 0
    var cursorDiagnostic: String?
    var style: Wire.LineNumberStyle = .hybrid
    var lnWidth: UInt8 = 0
    var signWidth: UInt8 = 0
    var denseEntries: [Wire.GutterEntry]?
    var residentIdentity: Wire.ResidentGutterIdentity?
    var retainResident = false
    var residentOverrides: [Wire.GutterEntry] = []
    var sawWindow = false
    var sawConfig = false
    var sawResidentOverrides = false
    var authorshipHeader: (kind: UInt8, base: UInt64, revision: UInt64)?
    var addedRegions: [Wire.AuthoredGutterRegion] = []
    var removedRegions: [Wire.AuthoredGutterRegion] = []
    var authorshipLabels: [UInt64: String]?
    var overviewHeader: (revision: UInt64, retain: Bool)?
    var overviewMarks: [Wire.DiagnosticOverviewMark] = []
    var sawOverviewMarks = false
    var reviewMarks: [UInt64: Wire.GutterReviewMark] = [:]

    for _ in 0..<gutterSectionCount {
        guard data.count >= gutterPos + 3 else { throw ProtocolDecodeError.malformed }
        let gsId = data[gutterPos]
        let gsLen = Int(try readU16(data, gutterPos + 1))
        let gsStart = gutterPos + 3
        let gsEnd = gsStart + gsLen
        guard data.count >= gsEnd else { throw ProtocolDecodeError.malformed }

        switch gsId {
        case 0x01: // Window: window_id(2) + row(2) + col(2) + height(2) + is_active(1) [+ width(2)]
            guard gsLen >= 9 else { break }
            sawWindow = true
            windowId = try readU16(data, gsStart)
            contentRow = try readU16(data, gsStart + 2)
            contentCol = try readU16(data, gsStart + 4)
            contentHeight = try readU16(data, gsStart + 6)
            isActive = data[gsStart + 8] != 0
            contentWidth = gsLen >= 11 ? try readU16(data, gsStart + 9) : 0

        case 0x02: // Config: cursor_line(4) + style(1) + ln_width(1) + sign_width(1)
            guard gsLen >= 7 else { break }
            sawConfig = true
            cursorLine = try readU32(data, gsStart)
            style = Wire.LineNumberStyle(rawValue: data[gsStart + 4]) ?? .hybrid
            lnWidth = data[gsStart + 5]
            signWidth = data[gsStart + 6]

        case 0x03: // Entries: count(2) + entries...
            guard denseEntries == nil, residentIdentity == nil, !sawResidentOverrides else {
                throw ProtocolDecodeError.malformed
            }
            denseEntries = try decodeGutterEntries(
                data: data, start: gsStart, end: gsEnd, strict: false
            )

        case 0x04: // Resident header: content_epoch(4) + line_count(4) + retain_overrides(1)
            guard residentIdentity == nil, denseEntries == nil, gsLen == 9 else {
                throw ProtocolDecodeError.malformed
            }
            let retainByte = data[gsStart + 8]
            guard retainByte == 0 || retainByte == 1 else { throw ProtocolDecodeError.malformed }
            residentIdentity = Wire.ResidentGutterIdentity(
                contentEpoch: try readU32(data, gsStart),
                lineCount: try readU32(data, gsStart + 4)
            )
            retainResident = retainByte == 1

        case 0x05: // Complete sparse resident override snapshot, repeatable for chunking.
            guard denseEntries == nil else { throw ProtocolDecodeError.malformed }
            sawResidentOverrides = true
            residentOverrides.append(contentsOf: try decodeGutterEntries(
                data: data, start: gsStart, end: gsEnd, strict: true
            ))

        case 0x06:
            guard authorshipHeader == nil, gsLen == 17 else { throw ProtocolDecodeError.malformed }
            let kind = data[gsStart]
            let base = try readU64(data, gsStart + 1)
            let revision = try readU64(data, gsStart + 9)
            switch kind {
            case 0 where base == 0 && revision != 0,
                 1 where base != 0 && revision == base,
                 2 where base != 0 && revision > base:
                authorshipHeader = (kind, base, revision)
            default: throw ProtocolDecodeError.malformed
            }

        case 0x07:
            guard let authorshipHeader, authorshipHeader.kind != 1 else { throw ProtocolDecodeError.malformed }
            try decodeAuthoredGutterRegions(data: data, start: gsStart, end: gsEnd, into: &addedRegions)

        case 0x08:
            guard authorshipHeader?.kind == 2 else { throw ProtocolDecodeError.malformed }
            try decodeAuthoredGutterRegions(data: data, start: gsStart, end: gsEnd, into: &removedRegions)

        case 0x09:
            guard cursorDiagnostic == nil, (3...4098).contains(gsLen),
                  Int(try readU16(data, gsStart)) == gsLen - 2,
                  let message = try decodeUTF8(data[(gsStart + 2)..<gsEnd]),
                  !message.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            else { throw ProtocolDecodeError.malformed }
            cursorDiagnostic = message

        case 0x0A: // Diagnostic overview: revision(8) + retain(1)
            guard overviewHeader == nil, gsLen == 9 else { throw ProtocolDecodeError.malformed }
            let revision = try readU64(data, gsStart)
            let retainByte = data[gsStart + 8]
            guard revision != 0, retainByte <= 1 else { throw ProtocolDecodeError.malformed }
            overviewHeader = (revision, retainByte == 1)

        case 0x0B: // Overview marks: count(2) + (line(4) + severity(1))..., strictly ascending across chunks
            guard let header = overviewHeader, !header.retain, gsLen >= 2 else { throw ProtocolDecodeError.malformed }
            let count = Int(try readU16(data, gsStart))
            guard gsLen == 2 + count * 5 else { throw ProtocolDecodeError.malformed }
            try FrameDecodeAccounting.reserve(.arrayEntries, count)
            overviewMarks.reserveCapacity(overviewMarks.count + count)
            var markPos = gsStart + 2
            for _ in 0..<count {
                let line = try readU32(data, markPos)
                guard let severity = GUIDiagnosticSeverity(rawValue: data[markPos + 4]),
                      overviewMarks.last.map({ $0.line < line }) ?? true else { throw ProtocolDecodeError.malformed }
                overviewMarks.append(Wire.DiagnosticOverviewMark(line: line, severity: severity))
                markPos += 5
            }
            sawOverviewMarks = true

        case 0x0C: // Review number-column marks: count(2) + (visual row ID(8) + kind(1))...
            guard gsLen >= 2 else { throw ProtocolDecodeError.malformed }
            let count = Int(try readU16(data, gsStart))
            guard gsLen == 2 + count * 9 else { throw ProtocolDecodeError.malformed }
            try FrameDecodeAccounting.reserve(.arrayEntries, count)
            var markPos = gsStart + 2
            for _ in 0..<count {
                let rowID = try readU64(data, markPos)
                guard let mark = Wire.GutterReviewMark(rawValue: data[markPos + 8]),
                      reviewMarks.updateValue(mark, forKey: rowID) == nil else {
                    throw ProtocolDecodeError.malformed
                }
                markPos += 9
            }

        case 0x0D:
            guard let authorshipHeader, authorshipHeader.kind != 1, authorshipLabels == nil else {
                throw ProtocolDecodeError.malformed
            }
            let (decoded, next) = try GeneratedProtocol.decodeGuiGutterAuthorshipLabels(data, gsStart, gsEnd)
            guard next == gsEnd else { throw ProtocolDecodeError.malformed }
            var labels: [UInt64: String] = [:]
            labels.reserveCapacity(decoded.count)
            var expectedBytes = 2
            for entry in decoded {
                guard entry.unit != 0, !entry.label.isEmpty,
                      labels.updateValue(entry.label, forKey: entry.unit) == nil else {
                    throw ProtocolDecodeError.malformed
                }
                expectedBytes += 10 + entry.label.utf8.count
            }
            guard gsLen == expectedBytes else { throw ProtocolDecodeError.malformed }
            authorshipLabels = labels

        default: break
        }

        gutterPos = gsStart + gsLen
    }

    let entryUpdate: Wire.GutterEntryUpdate
    if let denseEntries {
        guard residentIdentity == nil, !sawResidentOverrides else {
            throw ProtocolDecodeError.malformed
        }
        entryUpdate = .replace(Wire.GutterEntries(denseEntries))
    } else if let residentIdentity {
        guard sawWindow, sawConfig else { throw ProtocolDecodeError.malformed }
        if retainResident {
            guard !sawResidentOverrides else { throw ProtocolDecodeError.malformed }
            entryUpdate = .retainResident(residentIdentity)
        } else {
            guard sawResidentOverrides,
                  let entries = Wire.GutterEntries.resident(
                      contentEpoch: residentIdentity.contentEpoch,
                      lineCount: residentIdentity.lineCount,
                      overrides: residentOverrides
                  ) else { throw ProtocolDecodeError.malformed }
            entryUpdate = .replace(entries)
        }
    } else {
        throw ProtocolDecodeError.malformed
    }

    var authorship: Wire.GutterAuthorshipUpdate?
    if let header = authorshipHeader {
        guard sawWindow, sawConfig else { throw ProtocolDecodeError.malformed }
        switch header.kind {
        case 0: authorship = .snapshot(revision: header.revision, regions: addedRegions, unitLabels: authorshipLabels ?? [:])
        case 1: authorship = .retain(revision: header.revision)
        case 2: authorship = .patch(base: header.base, revision: header.revision, added: addedRegions, removed: removedRegions, labelsUpdate: authorshipLabels.map { .replace($0) } ?? .retain)
        default: throw ProtocolDecodeError.malformed
        }
    }

    var overviewUpdate: Wire.DiagnosticOverviewUpdate?
    if let overviewHeader {
        if overviewHeader.retain {
            overviewUpdate = .retain(revision: overviewHeader.revision)
        } else {
            guard sawOverviewMarks else { throw ProtocolDecodeError.malformed }
            overviewUpdate = .replace(Wire.DiagnosticOverview(revision: overviewHeader.revision, marks: overviewMarks))
        }
    }

    if cursorDiagnostic != nil {
        guard sawWindow, sawConfig, isActive else { throw ProtocolDecodeError.malformed }
        if let residentIdentity, cursorLine >= residentIdentity.lineCount {
            throw ProtocolDecodeError.malformed
        }
    }

    let windowGutter = Wire.WindowGutterUpdate(
        windowId: windowId, contentRow: contentRow, contentCol: contentCol,
        contentHeight: contentHeight, isActive: isActive, contentWidth: contentWidth,
        cursorLine: cursorLine, lineNumberStyle: style, lineNumberWidth: lnWidth,
        signColWidth: signWidth, entryUpdate: entryUpdate, authorshipUpdate: authorship,
        cursorDiagnostic: cursorDiagnostic, diagnosticOverviewUpdate: overviewUpdate,
        reviewMarks: reviewMarks
    )
    return (.guiGutter(data: windowGutter), gutterPos - offset)
}

func decodeGUIWindowContentCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // len32 command framing plus u32 section lengths:
    // opcode(1) + payload_len(4) + section_count(1) + sections...
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let wcPayloadLen = Int(try readU32(data, rest))
    let wcPayloadStart = rest + 4
    let wcPayloadEnd = wcPayloadStart + wcPayloadLen
    guard wcPayloadLen >= 1, data.count >= wcPayloadEnd else { throw ProtocolDecodeError.malformed }
    let wcSectionCount = Int(data[wcPayloadStart])
    var wcPos = wcPayloadStart + 1

    var wcWindowId: UInt16 = 0
    var wcFlags: UInt8 = 0
    var wcCursorRow: UInt16 = 0
    var wcCursorCol: UInt16 = 0
    var wcCursorShape: CursorShape = .block
    var wcScrollLeft: UInt16 = 0
    var wcContentEpoch: UInt32 = 0
    var wcRows: [GUIVisualRow] = []
    var wcOverlays = DecodedOverlaySections()
    var wcSawHeader = false
    var wcSawRows = false
    var wcHiddenRows: HiddenRowRanges?
    var wcFileIdentity: GUIFileIdentityUpdate?
    var wcFileIcon: GUIFileIconUpdate?
    var wcReviewSource: GUIReviewSourceUpdate?
    var wcMingaCursor: GUIMingaCursorUpdate?
    var wcExtraMingaCursors: [GUIMingaCursor]?

    for _ in 0..<wcSectionCount {
        guard wcPayloadEnd >= wcPos + 5 else { throw ProtocolDecodeError.malformed }
        let wcSId = data[wcPos]
        let wcSLen = Int(try readU32(data, wcPos + 1))
        let wcSStart = wcPos + 5
        guard wcPayloadEnd >= wcSStart + wcSLen else { throw ProtocolDecodeError.malformed }

        switch wcSId {
        case 0x01: // Header: window_id(2) + flags(1: full_refresh, cursor_visible, resident, resident_wrapped) + cursor_row(2) + cursor_col(2) + cursor_shape(1) + scroll_left(2) + optional content_epoch(4)
            guard !wcSawHeader, wcSLen >= 10 else { throw ProtocolDecodeError.malformed }
            wcSawHeader = true
            wcWindowId = try readU16(data, wcSStart)
            wcFlags = data[wcSStart + 2]
            guard wcFlags & 0x0C != 0x0C else { throw ProtocolDecodeError.malformed }
            wcCursorRow = try readU16(data, wcSStart + 3)
            wcCursorCol = try readU16(data, wcSStart + 5)
            wcCursorShape = CursorShape(rawValue: data[wcSStart + 7]) ?? .block
            wcScrollLeft = try readU16(data, wcSStart + 8)
            if wcSLen >= 14 {
                wcContentEpoch = try readU32(data, wcSStart + 10)
            }

        case 0x02: // Rows: row_count(4) + rows...
            guard !wcSawRows else { throw ProtocolDecodeError.malformed }
            wcSawRows = true
            wcRows = try decodeWindowContentRows(data: data, start: wcSStart, end: wcSStart + wcSLen)

        case 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0C:
            _ = try decodeOverlaySection(id: wcSId, data: data, start: wcSStart, length: wcSLen, end: wcSStart + wcSLen, into: &wcOverlays)

        case 0x0D: // Hidden rows: range_count(4) + (start_row(4) + row_count(4)) per range
            guard wcHiddenRows == nil else { throw ProtocolDecodeError.malformed }
            wcHiddenRows = try hiddenRowRanges(GeneratedProtocol.decodeGuiWindowContentHiddenRows(data, wcSStart, wcSStart + wcSLen), sectionEnd: wcSStart + wcSLen)

        case 0x0E:
            guard wcFileIdentity == nil else { throw ProtocolDecodeError.malformed }
            let end = wcSStart + wcSLen
            let (section, next) = try GeneratedProtocol.decodeGuiWindowContentFileIdentity(data, wcSStart, end)
            wcFileIdentity = try decodeFileIdentity(section.identity, next: next, start: wcSStart, end: end)

        case 0x0F:
            guard wcReviewSource == nil else { throw ProtocolDecodeError.malformed }
            let end = wcSStart + wcSLen
            let (source, next) = try GeneratedProtocol.decodePaneReviewSource(data, wcSStart, end)
            wcReviewSource = try decodeReviewSource(source, next: next, start: wcSStart, end: end)

        case 0x11:
            guard wcMingaCursor == nil else { throw ProtocolDecodeError.malformed }
            wcMingaCursor = try decodeMingaCursor(data, start: wcSStart, end: wcSStart + wcSLen)

        case 0x12:
            guard wcExtraMingaCursors == nil else { throw ProtocolDecodeError.malformed }
            wcExtraMingaCursors = try decodeExtraMingaCursors(data, start: wcSStart, end: wcSStart + wcSLen, allowsRowSplices: nil)

        case 0x13:
            guard wcFileIcon == nil else { throw ProtocolDecodeError.malformed }
            let end = wcSStart + wcSLen
            let (section, next) = try GeneratedProtocol.decodeGuiWindowContentFileIcon(data, wcSStart, end)
            wcFileIcon = try decodeFileIcon(section.icon, next: next, start: wcSStart, end: end)

        default: break
        }

        wcPos = wcSStart + wcSLen
    }
    guard wcPos == wcPayloadEnd, wcSawHeader, wcSawRows else { throw ProtocolDecodeError.malformed }
    // Only an unwrapped resident store hides rows. The section may precede the header, so the flags are checked after the loop.
    if wcHiddenRows != nil, wcFlags & 0x0C != 0x04 { throw ProtocolDecodeError.malformed }

    let resolvedMingaCursor = try resolveMingaCursorsUpdate(primary: wcMingaCursor, extra: wcExtraMingaCursors)
    let scrollPresentation = try validatedScrollPresentation(wcOverlays.scrollPresentation, windowId: wcWindowId, contentEpoch: wcContentEpoch)

    let content = try GUIWindowContent(
        windowId: wcWindowId,
        fullRefresh: (wcFlags & 0x01) != 0,
        contentEpoch: wcContentEpoch,
        cursorVisible: (wcFlags & 0x02) != 0,
        cursorRow: wcCursorRow,
        cursorCol: wcCursorCol,
        cursorShape: wcCursorShape,
        scrollLeft: wcScrollLeft,
        rowStoreMode: (wcFlags & 0x08) != 0 ? .residentWrapped : ((wcFlags & 0x04) != 0 ? .resident : .windowed),
        rows: wcRows,
        selection: wcOverlays.selection,
        searchMatches: wcOverlays.searchMatches,
        diagnosticUnderlines: wcOverlays.diagnosticUnderlines,
        documentHighlights: wcOverlays.documentHighlights,
        lineAnnotations: wcOverlays.lineAnnotations,
        paneGeometry: wcOverlays.paneGeometry,
        cursorline: wcOverlays.cursorline,
        scrollPresentation: scrollPresentation,
        accessibilityLabel: wcOverlays.accessibilityLabel,
        accessibilityGeneration: wcOverlays.accessibilityGeneration,
        accessibilityCursor: wcOverlays.accessibilityCursor,
        accessibilitySelectionRanges: wcOverlays.accessibilitySelectionRanges,
        hiddenRows: wcHiddenRows ?? .empty,
        fileIdentity: wcFileIdentity?.identity,
        fileIcon: wcFileIcon?.fileIcon,
        reviewSource: wcReviewSource?.source,
        mingaCursor: resolvedMingaCursor?.cursor,
        mingaCursors: resolvedMingaCursor?.cursors,
        residentLimit: FrameDecodeAccounting.residentLimit
    )
    return (.guiWindowContent(data: content), 1 + 4 + wcPayloadLen)
}

func decodeGUIWindowOverlayDeltaCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 12 else { throw ProtocolDecodeError.malformed }
    let windowId = try readU16(data, rest)
    let contentEpoch = try readU32(data, rest + 2)
    let flags = data[rest + 6]
    let cursorRow = try readU16(data, rest + 7)
    let cursorCol = try readU16(data, rest + 9)
    let cursorShape = CursorShape(rawValue: data[rest + 11]) ?? .block
    var pos = rest + 12
    let cursorline: GUICursorline?
    if flags & 0x02 != 0 {
        guard data.count >= pos + 5 else { throw ProtocolDecodeError.malformed }
        cursorline = GUICursorline(row: try readU16(data, pos), bg: try readU24(data, pos + 2))
        pos += 5
    } else {
        cursorline = nil
    }
    let cursorUTF16 = try readU32(data, pos)
    pos += 4
    var overlays = DecodedOverlaySections()
    if flags & 0x04 != 0 {
        let length = 2 + 9 * Int(try readU16(data, pos))
        let end = pos + length
        guard end <= data.count else { throw ProtocolDecodeError.malformed }
        _ = try decodeOverlaySection(id: 0x06, data: data, start: pos, length: length, end: end, into: &overlays)
        pos = end
    }
    let delta = GUIWindowOverlayDelta(
        windowId: windowId, contentEpoch: contentEpoch, cursorVisible: flags & 0x01 != 0,
        cursorRow: cursorRow, cursorCol: cursorCol, cursorShape: cursorShape,
        cursorline: cursorline, accessibilityCursorUTF16: cursorUTF16 == UInt32.max ? nil : cursorUTF16,
        documentHighlights: overlays.documentHighlights
    )
    return (.guiWindowOverlayDelta(data: delta), pos - offset)
}

func decodeGUISplitSeparatorsCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // border_color_rgb(3) + vertical_count(1)
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let sepR = data[rest]
    let sepG = data[rest + 1]
    let sepB = data[rest + 2]
    let sepColor: UInt32 = (UInt32(sepR) << 16) | (UInt32(sepG) << 8) | UInt32(sepB)
    let vertCount = Int(data[rest + 3])
    var sepPos = rest + 4
    var verts: [Wire.VerticalSeparator] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, vertCount)
    verts.reserveCapacity(vertCount)
    for _ in 0..<vertCount {
        // col(2) + start_row(2) + end_row(2)
        guard data.count >= sepPos + 6 else { throw ProtocolDecodeError.malformed }
        let col = try readU16(data, sepPos)
        let startRow = try readU16(data, sepPos + 2)
        let endRow = try readU16(data, sepPos + 4)
        sepPos += 6
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        verts.append(Wire.VerticalSeparator(col: col, startRow: startRow, endRow: endRow))
    }
    // horizontal_count(1)
    guard data.count >= sepPos + 1 else { throw ProtocolDecodeError.malformed }
    let horizCount = Int(data[sepPos]); sepPos += 1
    var horizs: [Wire.HorizontalSeparator] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, horizCount)
    horizs.reserveCapacity(horizCount)
    for _ in 0..<horizCount {
        // row(2) + col(2) + width(2)
        guard data.count >= sepPos + 6 else { throw ProtocolDecodeError.malformed }
        let hRow = try readU16(data, sepPos)
        let hCol = try readU16(data, sepPos + 2)
        let hWidth = try readU16(data, sepPos + 4)
        sepPos += 6
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        horizs.append(Wire.HorizontalSeparator(row: hRow, col: hCol, width: hWidth))
    }
    return (.guiSplitSeparators(borderColor: sepColor, verticals: verts, horizontals: horizs),
            sepPos - offset)
}

func decodeGUIIndentGuidesCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // Forward-compatible format: opcode(1) + payload_length(2) + payload
    // Payload: window_id(2) + tab_width(1) + active_guide_col(2) + guide_count(1) + guide_cols(2 each)
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let igPayloadLen = Int(try readU16(data, rest))
    guard data.count >= rest + 2 + igPayloadLen, igPayloadLen >= 6 else {
        throw ProtocolDecodeError.malformed
    }
    let igStart = rest + 2
    let igWinId = try readU16(data, igStart)
    let igTabWidth = data[igStart + 2]
    let igActiveCol = try readU16(data, igStart + 3)
    let igGuideCount = Int(data[igStart + 5])
    var igCols: [UInt16] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, igGuideCount)
    igCols.reserveCapacity(igGuideCount)
    var igPos = igStart + 6
    for _ in 0..<igGuideCount {
        guard igPos + 2 <= rest + 2 + igPayloadLen else { break }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        igCols.append(try readU16(data, igPos))
        igPos += 2
    }
    var igLineLevels: [UInt8] = []
    let igEnd = rest + 2 + igPayloadLen
    if igPos + 2 <= igEnd {
        let igLineCount = Int(try readU16(data, igPos))
        igPos += 2
        try FrameDecodeAccounting.reserve(.arrayEntries, igLineCount)
        igLineLevels.reserveCapacity(igLineCount)
        for _ in 0..<igLineCount {
            guard igPos < igEnd else { break }
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            igLineLevels.append(data[igPos])
            igPos += 1
        }
    }
    let igData = IndentGuideData(windowId: igWinId, tabWidth: igTabWidth,
                                 activeGuideCol: igActiveCol, guideCols: igCols,
                                 lineIndentLevels: igLineLevels)
    return (.guiIndentGuides(data: igData), 1 + 2 + igPayloadLen)
}

func decodeGUILineSpacingCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // Forward-compatible format: opcode(1) + payload_length(2) + spacing_x100(2)
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let lsPayloadLen = Int(try readU16(data, rest))
    guard data.count >= rest + 2 + lsPayloadLen, lsPayloadLen >= 2 else {
        throw ProtocolDecodeError.malformed
    }
    let spacingX100 = try readU16(data, rest + 2)
    let spacing = Float(spacingX100) / 100.0
    return (.guiLineSpacing(spacing: spacing), 1 + 2 + lsPayloadLen)
}

func decodeGUICursorAnimationCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // Forward-compatible format: opcode(1) + payload_length(2) + enabled(1)
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let caPayloadLen = Int(try readU16(data, rest))
    guard data.count >= rest + 2 + caPayloadLen, caPayloadLen >= 1 else {
        throw ProtocolDecodeError.malformed
    }
    return (.guiCursorAnimation(enabled: data[rest + 2] != 0), 1 + 2 + caPayloadLen)
}

func decodeGUIFocusOwnerCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU16(data, rest))
    guard payloadLength == 10, data.count >= rest + 2 + payloadLength else {
        throw ProtocolDecodeError.malformed
    }
    let start = rest + 2
    let surface = data[start + 1]
    guard data[start] <= 3, surface <= Wire.FocusOwner.quickfixSurface,
          surface < Wire.FocusOwner.actMenuSurface || data[start] == Wire.FocusOwner.Responder.editorView.rawValue else {
        throw ProtocolDecodeError.malformed
    }
    let (fields, _) = try GeneratedProtocol.decodeGuiFocusOwnerFields(data, start, start + payloadLength)
    let owner = Wire.FocusOwner(
        responder: fields.responder, surface: fields.surface,
        windowID: fields.windowID, generation: fields.generation
    )
    return (.guiFocusOwner(owner), 3 + payloadLength)
}

func decodeWindowRowsDelta(data: Data, offset: Int,
                           allowsRowSplices: Bool) throws -> (GUIWindowRowsDelta, Int) {
    let rest = offset + 1
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let sectionCount = Int(data[rest])
    var pos = rest + 1

    var windowId: UInt16 = 0
    var contentEpoch: UInt32 = 0
    var cursorVisible = true
    var cursorRow: UInt16 = 0
    var cursorCol: UInt16 = 0
    var cursorShape: CursorShape = .block
    var scrollLeft: UInt16 = 0
    var rows: [GUIWindowRowDeltaEntry] = []
    var baseRowCount: UInt32?
    var resultRowCount: UInt32?
    var rowSplices: [GUIWindowRowSplice]?
    var overlays = DecodedOverlaySections()
    var sawHeader = false
    var sawRows = false
    var sawRowSplices = false
    var hiddenRows: HiddenRowRanges?
    var fileIdentity: GUIFileIdentityUpdate?
    var fileIcon: GUIFileIconUpdate?
    var reviewSource: GUIReviewSourceUpdate?
    var mingaCursor: GUIMingaCursorUpdate?
    var extraMingaCursors: [GUIMingaCursor]?

    for _ in 0..<sectionCount {
        let section = try readSection32(data, at: pos, containingEnd: data.endIndex)
        let sectionId = section.id
        let sectionStart = section.start
        let sectionEnd = section.end
        let sectionLen = sectionEnd - sectionStart

        switch sectionId {
        case 0x01:
            guard !sawHeader, sectionLen >= 14 else { throw ProtocolDecodeError.malformed }
            sawHeader = true
            windowId = try readU16(data, sectionStart)
            contentEpoch = try readU32(data, sectionStart + 2)
            cursorVisible = data[sectionStart + 6] & 0x01 != 0
            cursorRow = try readU16(data, sectionStart + 7)
            cursorCol = try readU16(data, sectionStart + 9)
            cursorShape = CursorShape(rawValue: data[sectionStart + 11]) ?? .block
            scrollLeft = try readU16(data, sectionStart + 12)

        case 0x02:
            guard !sawRows, !sawRowSplices else { throw ProtocolDecodeError.malformed }
            sawRows = true
            rows = try decodeWindowDeltaRows(data: data, start: sectionStart, end: sectionEnd)

        case 0x0B:
            guard allowsRowSplices, !sawRows, !sawRowSplices else {
                throw ProtocolDecodeError.malformed
            }
            sawRowSplices = true
            (baseRowCount, resultRowCount, rowSplices) = try decodeWindowRowSplices(
                data: data, start: sectionStart, end: sectionEnd
            )

        case 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0C:
            _ = try decodeOverlaySection(id: sectionId, data: data, start: sectionStart, length: sectionLen, end: sectionEnd, into: &overlays)

        case 0x0D:
            // A1 and A2 inherit the committed store mode, so applying the delta rejects the section outside an unwrapped resident store.
            guard hiddenRows == nil else { throw ProtocolDecodeError.malformed }
            hiddenRows = try allowsRowSplices
                ? hiddenRowRanges(GeneratedProtocol.decodeGuiWindowRowsDeltaHiddenRows(data, sectionStart, sectionEnd), sectionEnd: sectionEnd)
                : hiddenRowRanges(GeneratedProtocol.decodeGuiWindowViewportDeltaHiddenRows(data, sectionStart, sectionEnd), sectionEnd: sectionEnd)

        case 0x0E:
            guard fileIdentity == nil else { throw ProtocolDecodeError.malformed }
            if allowsRowSplices {
                let (section, next) = try GeneratedProtocol.decodeGuiWindowRowsDeltaFileIdentity(data, sectionStart, sectionEnd)
                fileIdentity = try decodeFileIdentity(section.identity, next: next, start: sectionStart, end: sectionEnd)
            } else {
                let (section, next) = try GeneratedProtocol.decodeGuiWindowViewportDeltaFileIdentity(data, sectionStart, sectionEnd)
                fileIdentity = try decodeFileIdentity(section.identity, next: next, start: sectionStart, end: sectionEnd)
            }

        case 0x0F:
            guard reviewSource == nil else { throw ProtocolDecodeError.malformed }
            let (source, next) = try GeneratedProtocol.decodePaneReviewSource(data, sectionStart, sectionEnd)
            reviewSource = try decodeReviewSource(source, next: next, start: sectionStart, end: sectionEnd)

        case 0x11:
            guard mingaCursor == nil else { throw ProtocolDecodeError.malformed }
            mingaCursor = try decodeMingaCursor(data, start: sectionStart, end: sectionEnd)

        case 0x12:
            guard extraMingaCursors == nil else { throw ProtocolDecodeError.malformed }
            extraMingaCursors = try decodeExtraMingaCursors(data, start: sectionStart, end: sectionEnd, allowsRowSplices: allowsRowSplices)

        case 0x13:
            guard fileIcon == nil else { throw ProtocolDecodeError.malformed }
            if allowsRowSplices {
                let (section, next) = try GeneratedProtocol.decodeGuiWindowRowsDeltaFileIcon(data, sectionStart, sectionEnd)
                fileIcon = try decodeFileIcon(section.icon, next: next, start: sectionStart, end: sectionEnd)
            } else {
                let (section, next) = try GeneratedProtocol.decodeGuiWindowViewportDeltaFileIcon(data, sectionStart, sectionEnd)
                fileIcon = try decodeFileIcon(section.icon, next: next, start: sectionStart, end: sectionEnd)
            }

        default:
            break
        }

        pos = sectionEnd
    }

    guard sawHeader, sawRows != sawRowSplices else { throw ProtocolDecodeError.malformed }
    let resolvedMingaCursor = try resolveMingaCursorsUpdate(primary: mingaCursor, extra: extraMingaCursors)
    let scrollPresentation = try validatedScrollPresentation(overlays.scrollPresentation, windowId: windowId, contentEpoch: contentEpoch)

    let delta: GUIWindowRowsDelta
    if let baseRowCount, let resultRowCount, let rowSplices {
        delta = GUIWindowRowsDelta(
            windowId: windowId, contentEpoch: contentEpoch, cursorVisible: cursorVisible,
            cursorRow: cursorRow, cursorCol: cursorCol, cursorShape: cursorShape,
            scrollLeft: scrollLeft, baseRowCount: baseRowCount,
            resultRowCount: resultRowCount, rowSplices: rowSplices,
            selection: overlays.selection, searchMatches: overlays.searchMatches,
            diagnosticUnderlines: overlays.diagnosticUnderlines,
            documentHighlights: overlays.documentHighlights,
            lineAnnotations: overlays.lineAnnotations, paneGeometry: overlays.paneGeometry,
            cursorline: overlays.cursorline, scrollPresentation: scrollPresentation,
            accessibilityLabel: overlays.accessibilityLabel,
            accessibilityGeneration: overlays.accessibilityGeneration,
            accessibilityCursor: overlays.accessibilityCursor,
            accessibilitySelectionRanges: overlays.accessibilitySelectionRanges,
            hiddenRows: hiddenRows,
            fileIdentityUpdate: fileIdentity, fileIconUpdate: fileIcon, reviewSourceUpdate: reviewSource, mingaCursorUpdate: resolvedMingaCursor
        )
    } else {
        delta = GUIWindowRowsDelta(
            windowId: windowId, contentEpoch: contentEpoch, cursorVisible: cursorVisible,
            cursorRow: cursorRow, cursorCol: cursorCol, cursorShape: cursorShape,
            scrollLeft: scrollLeft, rows: rows, selection: overlays.selection,
            searchMatches: overlays.searchMatches,
            diagnosticUnderlines: overlays.diagnosticUnderlines,
            documentHighlights: overlays.documentHighlights,
            lineAnnotations: overlays.lineAnnotations, paneGeometry: overlays.paneGeometry,
            cursorline: overlays.cursorline, scrollPresentation: scrollPresentation,
            accessibilityLabel: overlays.accessibilityLabel,
            accessibilityGeneration: overlays.accessibilityGeneration,
            accessibilityCursor: overlays.accessibilityCursor,
            accessibilitySelectionRanges: overlays.accessibilitySelectionRanges,
            hiddenRows: hiddenRows,
            fileIdentityUpdate: fileIdentity, fileIconUpdate: fileIcon, reviewSourceUpdate: reviewSource, mingaCursorUpdate: resolvedMingaCursor
        )
    }

    return (delta, pos - offset)
}

func decodeResidentSemantics(data: Data, offset: Int) throws -> (GUIResidentSemanticsUpdate, Int) {
    guard data.count - offset >= 5 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU32(data, offset + 1))
    guard payloadLength <= data.count - offset - 5 else { throw ProtocolDecodeError.malformed }
    let end = offset + 5 + payloadLength
    var cursor = ResidentSemanticWireCursor(data: data, end: end, position: offset + 5)
    let version = try cursor.uint8(), mode = try cursor.uint8(), windowId = try cursor.uint16()
    let contentEpoch = try cursor.uint32(), baseRevision = try cursor.uint32(), revision = try cursor.uint32()
    let targetRowRevision = try cursor.uint32(), rowCount = try cursor.uint32()
    let firstRowId = try cursor.uint64(), lastRowId = try cursor.uint64(), flags = try cursor.uint8()
    guard flags & 0x80 == 0, flags & 0x48 != 0x48, flags & 0x30 != 0x30 else { throw ProtocolDecodeError.malformed }
    let residentCursor = GUIResidentCursor(eligible: flags & 0x01 != 0, row: try cursor.uint32(), col: try cursor.uint16())
    let cursorline = flags & 0x02 == 0 ? nil : GUIResidentCursorline(row: try cursor.uint32(), bg: try cursor.uint24())
    let selection: GUIResidentSelection?
    if flags & 0x04 != 0 {
        guard let type = GUISelectionType(rawValue: try cursor.uint8()), type != .block else { throw ProtocolDecodeError.malformed }
        selection = GUIResidentSelection(type: type, startRow: try cursor.uint32(), startCol: try cursor.uint16(), endRow: try cursor.uint32(), endCol: try cursor.uint16())
    } else { selection = nil }
    let tabWidth = try cursor.uint8(), activeGuideCol = try cursor.uint16()
    let guideColCount = Int(try cursor.uint16())
    guard guideColCount <= (end - cursor.position) / 2 else { throw ProtocolDecodeError.malformed }
    try FrameDecodeAccounting.reserve(.arrayEntries, guideColCount)
    var guideCols: [UInt16] = []; guideCols.reserveCapacity(guideColCount)
    for _ in 0..<guideColCount { guideCols.append(try cursor.uint16()) }
    let spliceCount = Int(try cursor.uint16())
    guard spliceCount <= (end - cursor.position) / 12 else { throw ProtocolDecodeError.malformed }
    try FrameDecodeAccounting.reserve(.arrayEntries, spliceCount)
    var splices: [GUIResidentRowSplice] = []; splices.reserveCapacity(spliceCount)
    for _ in 0..<spliceCount { splices.append(GUIResidentRowSplice(start: try cursor.uint32(), deleteCount: try cursor.uint32(), insertCount: try cursor.uint32())) }
    let guideReplacementCount = Int(try cursor.uint16())
    try FrameDecodeAccounting.reserve(.arrayEntries, guideReplacementCount)
    var guideReplacements: [GUIResidentGuideReplacement] = []; guideReplacements.reserveCapacity(guideReplacementCount)
    for _ in 0..<guideReplacementCount {
        let start = try cursor.uint32(), replacementEnd = try cursor.uint32(), runCount = Int(try cursor.uint32())
        guard runCount <= (end - cursor.position) / 10 else { throw ProtocolDecodeError.malformed }
        try FrameDecodeAccounting.reserve(.arrayEntries, runCount)
        var runs: [GUIResidentGuideRun] = []; runs.reserveCapacity(runCount)
        for _ in 0..<runCount { runs.append(GUIResidentGuideRun(start: try cursor.uint32(), end: try cursor.uint32(), level: try cursor.uint16())) }
        guideReplacements.append(GUIResidentGuideReplacement(start: start, end: replacementEnd, runs: runs))
    }
    let diagnostics: GUIResidentDiagnosticUpdate
    if flags & 0x08 != 0 {
        diagnostics = .replace(try decodeResidentDiagnostics(cursor: &cursor, count: Int(try cursor.uint32())))
    } else if flags & 0x40 != 0 {
        let count = Int(try cursor.uint16()); try FrameDecodeAccounting.reserve(.arrayEntries, count)
        var replacements: [GUIResidentDiagnosticReplacement] = []; replacements.reserveCapacity(count)
        for _ in 0..<count { let start = try cursor.uint32(), replacementEnd = try cursor.uint32(); let values = try decodeResidentDiagnostics(cursor: &cursor, count: Int(try cursor.uint32())); replacements.append(GUIResidentDiagnosticReplacement(start: start, end: replacementEnd, diagnostics: values)) }
        diagnostics = .replaceRanges(replacements)
    } else { diagnostics = .retain }
    let annotations: GUIResidentAnnotationUpdate
    if flags & 0x10 != 0 {
        annotations = .replace(try decodeResidentAnnotations(cursor: &cursor, count: Int(try cursor.uint32())))
    } else if flags & 0x20 != 0 {
        let count = Int(try cursor.uint16()); try FrameDecodeAccounting.reserve(.arrayEntries, count)
        var replacements: [GUIResidentAnnotationReplacement] = []; replacements.reserveCapacity(count)
        for _ in 0..<count { let start = try cursor.uint32(), replacementEnd = try cursor.uint32(); let values = try decodeResidentAnnotations(cursor: &cursor, count: Int(try cursor.uint32())); replacements.append(GUIResidentAnnotationReplacement(start: start, end: replacementEnd, annotations: values)) }
        annotations = .replaceRanges(replacements)
    } else { annotations = .retain }
    guard cursor.position == end else { throw ProtocolDecodeError.malformed }
    let header = GUIResidentSemanticsHeader(version: version, mode: mode, windowId: windowId, contentEpoch: contentEpoch, baseRevision: baseRevision, revision: revision, targetRowRevision: targetRowRevision, rowCount: rowCount, firstRowId: firstRowId, lastRowId: lastRowId)
    let guides = GUIResidentGuideUpdate(tabWidth: tabWidth, activeGuideCol: activeGuideCol, guideCols: guideCols, rowSplices: splices, replacements: guideReplacements)
    return (GUIResidentSemanticsUpdate(header: header, cursor: residentCursor, cursorline: cursorline, selection: selection, guides: guides, diagnostics: diagnostics, annotations: annotations), 5 + payloadLength)
}

private struct ResidentSemanticWireCursor {
    let data: Data
    let end: Int
    var position: Int
    mutating func uint8() throws -> UInt8 { guard position < end else { throw ProtocolDecodeError.malformed }; defer { position += 1 }; return data[position] }
    mutating func uint16() throws -> UInt16 { guard end - position >= 2 else { throw ProtocolDecodeError.malformed }; defer { position += 2 }; return try readU16(data, position) }
    mutating func uint24() throws -> UInt32 { guard end - position >= 3 else { throw ProtocolDecodeError.malformed }; defer { position += 3 }; return try readU24(data, position) }
    mutating func uint32() throws -> UInt32 { guard end - position >= 4 else { throw ProtocolDecodeError.malformed }; defer { position += 4 }; return try readU32(data, position) }
    mutating func uint64() throws -> UInt64 { guard end - position >= 8 else { throw ProtocolDecodeError.malformed }; defer { position += 8 }; return try readU64(data, position) }
    mutating func string16() throws -> String { let count = Int(try uint16()); guard end - position >= count, let value = try decodeUTF8(data[position..<(position + count)]) else { throw ProtocolDecodeError.malformed }; position += count; return value }
}

private func decodeResidentDiagnostics(cursor: inout ResidentSemanticWireCursor, count: Int) throws -> [GUIResidentDiagnostic] {
    guard count >= 0, count <= (cursor.end - cursor.position) / 13 else { throw ProtocolDecodeError.malformed }
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    var values: [GUIResidentDiagnostic] = []; values.reserveCapacity(count)
    for _ in 0..<count { let startRow = try cursor.uint32(); let startCol = try cursor.uint16(); let endRow = try cursor.uint32(); let endCol = try cursor.uint16(); guard let severity = GUIDiagnosticSeverity(rawValue: try cursor.uint8()) else { throw ProtocolDecodeError.malformed }; values.append(GUIResidentDiagnostic(startRow: startRow, startCol: startCol, endRow: endRow, endCol: endCol, severity: severity)) }
    return values
}

private func decodeResidentAnnotations(cursor: inout ResidentSemanticWireCursor, count: Int) throws -> [GUIResidentAnnotation] {
    guard count >= 0, count <= (cursor.end - cursor.position) / 15 else { throw ProtocolDecodeError.malformed }
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    var values: [GUIResidentAnnotation] = []; values.reserveCapacity(count)
    for _ in 0..<count { let row = try cursor.uint32(); guard let kind = GUILineAnnotationKind(rawValue: try cursor.uint8()) else { throw ProtocolDecodeError.malformed }; values.append(GUIResidentAnnotation(row: row, kind: kind, fg: try cursor.uint24(), bg: try cursor.uint24(), text: try cursor.string16())) }
    return values
}

// MARK: - Shared overlay section decoding

/// Accumulator for overlay sections 0x03-0x0A shared by OP_GUI_WINDOW_CONTENT
/// and the window-rows-delta decoder.
private struct DecodedOverlaySections {
    var selection: GUISelectionOverlay? = nil
    var searchMatches: [GUISearchMatch] = []
    var diagnosticUnderlines: [GUIDiagnosticUnderline] = []
    var documentHighlights: [GUIDocumentHighlight] = []
    var lineAnnotations: [GUILineAnnotation] = []
    var paneGeometry: GUIPaneGeometry? = nil
    var cursorline: GUICursorline? = nil
    var scrollPresentation: GUIScrollPresentation? = nil
    var accessibilityLabel = ""
    var accessibilityGeneration: UInt64 = 0
    var accessibilityCursor: GUIAccessibilityCursor? = nil
    var accessibilitySelectionRanges: [GUIAccessibilityRange] = []
}

/// Decodes a single overlay section (IDs 0x03-0x0A) into `sections`.
/// Returns true if the section ID was handled, false otherwise.
private func decodeOverlaySection(id: UInt8, data: Data, start: Int, length: Int, end: Int, into sections: inout DecodedOverlaySections) throws -> Bool {
    switch id {
    case 0x03: // Selection
        guard length >= 1 else { break }
        let selType = data[start]
        if selType != 0, length >= 9 {
            sections.selection = GUISelectionOverlay(
                type: GUISelectionType(rawValue: selType) ?? .char,
                startRow: try readU16(data, start + 1), startCol: try readU16(data, start + 3),
                endRow: try readU16(data, start + 5), endCol: try readU16(data, start + 7)
            )
        }
        return true

    case 0x04: // Search matches
        guard length >= 2 else { break }
        let count = Int(try readU16(data, start))
        try FrameDecodeAccounting.reserve(.overlays, count)
        try FrameDecodeAccounting.reserve(.arrayEntries, count)
        sections.searchMatches.reserveCapacity(count)
        var pos = start + 2
        for _ in 0..<count {
            guard pos + 7 <= end else { break }
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            sections.searchMatches.append(GUISearchMatch(
                row: try readU16(data, pos), startCol: try readU16(data, pos + 2),
                endCol: try readU16(data, pos + 4), isCurrent: data[pos + 6] != 0
            ))
            pos += 7
        }
        return true

    case 0x05: // Diagnostics
        guard length >= 2 else { break }
        let count = Int(try readU16(data, start))
        try FrameDecodeAccounting.reserve(.overlays, count)
        try FrameDecodeAccounting.reserve(.arrayEntries, count)
        sections.diagnosticUnderlines.reserveCapacity(count)
        var pos = start + 2
        for _ in 0..<count {
            guard pos + 9 <= end else { break }
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            sections.diagnosticUnderlines.append(GUIDiagnosticUnderline(
                startRow: try readU16(data, pos), startCol: try readU16(data, pos + 2),
                endRow: try readU16(data, pos + 4), endCol: try readU16(data, pos + 6),
                severity: GUIDiagnosticSeverity(rawValue: data[pos + 8]) ?? .error
            ))
            pos += 9
        }
        return true

    case 0x06: // Document highlights
        guard length >= 2 else { break }
        let count = Int(try readU16(data, start))
        try FrameDecodeAccounting.reserve(.overlays, count)
        try FrameDecodeAccounting.reserve(.arrayEntries, count)
        sections.documentHighlights.reserveCapacity(count)
        var pos = start + 2
        for _ in 0..<count {
            guard pos + 9 <= end else { break }
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            sections.documentHighlights.append(GUIDocumentHighlight(
                startRow: try readU16(data, pos), startCol: try readU16(data, pos + 2),
                endRow: try readU16(data, pos + 4), endCol: try readU16(data, pos + 6),
                kind: GUIDocumentHighlightKind(rawValue: data[pos + 8]) ?? .text
            ))
            pos += 9
        }
        return true

    case 0x07: // Line annotations
        guard length >= 2 else { break }
        let count = Int(try readU16(data, start))
        try FrameDecodeAccounting.reserve(.overlays, count)
        try FrameDecodeAccounting.reserve(.arrayEntries, count)
        sections.lineAnnotations.reserveCapacity(count)
        var pos = start + 2
        for _ in 0..<count {
            guard pos + 11 <= end else { break }
            let annRow = try readU16(data, pos)
            let annKind = GUILineAnnotationKind(rawValue: data[pos + 2]) ?? .inlinePill
            let annFg = try readU24(data, pos + 3)
            let annBg = try readU24(data, pos + 6)
            let annTextLen = Int(try readU16(data, pos + 9))
            pos += 11
            guard pos + annTextLen <= end else { break }
            let annText = try decodeUTF8(data[pos..<(pos + annTextLen)]) ?? ""
            pos += annTextLen
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            sections.lineAnnotations.append(GUILineAnnotation(row: annRow, kind: annKind, fg: annFg, bg: annBg, text: annText))
        }
        return true

    case 0x08: // Pane geometry
        sections.paneGeometry = try decodePaneGeometry(data: data, start: start, end: end)
        return true

    case 0x09: // Cursorline
        guard length >= 5 else { break }
        sections.cursorline = GUICursorline(row: try readU16(data, start), bg: try readU24(data, start + 2))
        return true

    case 0x0A: // ScrollPresentation
        sections.scrollPresentation = try decodeScrollPresentation(data: data, start: start, end: end)
        return true

    case 0x0C: // Accessibility identity and label
        guard length >= 18 else { throw ProtocolDecodeError.malformed }
        sections.accessibilityGeneration = try readU64(data, start)
        let cursorRow = try readU16(data, start + 8)
        let cursorUTF16 = try readU32(data, start + 10)
        if cursorRow != UInt16.max && cursorUTF16 != UInt32.max {
            sections.accessibilityCursor = GUIAccessibilityCursor(row: cursorRow, utf16: cursorUTF16)
        }
        let rangeCount = Int(try readU16(data, start + 14))
        try FrameDecodeAccounting.reserve(.overlays, rangeCount)
        try FrameDecodeAccounting.reserve(.arrayEntries, rangeCount)
        var position = start + 16
        sections.accessibilitySelectionRanges.reserveCapacity(rangeCount)
        for _ in 0..<rangeCount {
            guard position + 10 <= end else { throw ProtocolDecodeError.malformed }
            sections.accessibilitySelectionRanges.append(GUIAccessibilityRange(
                row: try readU16(data, position),
                startUTF16: try readU32(data, position + 2),
                endUTF16: try readU32(data, position + 6)
            ))
            position += 10
        }
        guard position + 2 <= end else { throw ProtocolDecodeError.malformed }
        let labelLength = Int(try readU16(data, position))
        position += 2
        guard position + labelLength == end else { throw ProtocolDecodeError.malformed }
        sections.accessibilityLabel = try decodeUTF8(data[position..<end]) ?? ""
        return true

    default:
        return false
    }
    return true
}

private func decodeFileIdentity(_ value: GeneratedProtocol.PaneFileIdentity, next: Int, start: Int, end: Int) throws -> GUIFileIdentityUpdate {
    // Flags, three string16 headers, plus the three strings. The generated
    // reader substitutes "" for invalid UTF-8; never accept that as a clear.
    guard next == end,
          end - start == 7 + value.basename.utf8.count + value.directory.utf8.count + value.qualifier.utf8.count else {
        throw ProtocolDecodeError.malformed
    }
    if value.flags == 0, value.basename.isEmpty, value.directory.isEmpty, value.qualifier.isEmpty {
        return .clear
    }
    guard !value.basename.isEmpty else { throw ProtocolDecodeError.malformed }
    return .set(GUIFileIdentity(
        basename: value.basename, directory: value.directory, qualifier: value.qualifier,
        isFocused: value.flags & 1 != 0, isModified: value.flags & 2 != 0, showsLabel: value.flags & 4 != 0
    ))
}

private func decodeFileIcon(_ value: GeneratedProtocol.PaneFileIcon, next: Int, start: Int, end: Int) throws -> GUIFileIconUpdate {
    guard next == end, end - start == 4 + value.icon.utf8.count else {
        throw ProtocolDecodeError.malformed
    }
    if value.icon.isEmpty, value.color == 0 {
        return .clear
    }
    return .set(GUIFileIcon(icon: value.icon, color: value.color))
}

private func decodeReviewSource(_ value: GeneratedProtocol.PaneReviewSource, next: Int, start: Int, end: Int) throws -> GUIReviewSourceUpdate {
    guard next == end, end - start == 10 + value.path.utf8.count else {
        throw ProtocolDecodeError.malformed
    }
    if value.ordinal == 0, value.total == 0, value.path.isEmpty { return .clear }
    guard value.ordinal > 0, value.ordinal <= value.total, !value.path.isEmpty else {
        throw ProtocolDecodeError.malformed
    }
    return .set(GUIReviewSource(ordinal: value.ordinal, total: value.total, path: value.path))
}

private func decodeMingaCursor(_ data: Data, start: Int, end: Int) throws -> GUIMingaCursorUpdate {
    let (value, next) = try GeneratedProtocol.decodePaneMingaCursor(data, start, end)
    guard next == end,
          end - start == 22 + value.title.utf8.count + value.target.utf8.count + value.label.utf8.count else {
        throw ProtocolDecodeError.malformed
    }
    if value.rowID == 0, value.column == 0, value.labelColumn == 0, value.title.isEmpty, value.target.isEmpty, value.label.isEmpty {
        return .clear
    }
    guard value.rowID != 0, value.labelColumn > value.column, !value.title.isEmpty, !value.target.isEmpty, !value.label.isEmpty else {
        throw ProtocolDecodeError.malformed
    }
    return .set(GUIMingaCursor(rowID: value.rowID, column: value.column, labelColumn: value.labelColumn, label: value.label, title: value.title, target: value.target))
}

private func decodeExtraMingaCursors(_ data: Data, start: Int, end: Int, allowsRowSplices: Bool?) throws -> [GUIMingaCursor] {
    let (values, next): ([GeneratedProtocol.PaneMingaCursor], Int) = switch allowsRowSplices {
    case nil:
        try GeneratedProtocol.decodeGuiWindowContentMingaCursors(data, start, end)
    case true?:
        try GeneratedProtocol.decodeGuiWindowRowsDeltaMingaCursors(data, start, end)
    case false?:
        try GeneratedProtocol.decodeGuiWindowViewportDeltaMingaCursors(data, start, end)
    }
    guard next == end else { throw ProtocolDecodeError.malformed }
    var expectedBytes = 2
    var cursors: [GUIMingaCursor] = []
    cursors.reserveCapacity(values.count)
    for value in values {
        guard value.rowID != 0, value.labelColumn > value.column, !value.title.isEmpty, !value.target.isEmpty, !value.label.isEmpty else {
            throw ProtocolDecodeError.malformed
        }
        expectedBytes += 22 + value.title.utf8.count + value.target.utf8.count + value.label.utf8.count
        cursors.append(GUIMingaCursor(rowID: value.rowID, column: value.column, labelColumn: value.labelColumn, label: value.label, title: value.title, target: value.target))
    }
    guard end - start == expectedBytes else { throw ProtocolDecodeError.malformed }
    return cursors
}

private func resolveMingaCursorsUpdate(primary: GUIMingaCursorUpdate?, extra: [GUIMingaCursor]?) throws -> GUIMingaCursorUpdate? {
    guard let extra else { return primary }
    guard case .set(let first) = primary else { throw ProtocolDecodeError.malformed }
    return extra.isEmpty ? .set(first) : .setMany([first] + extra)
}

/// Checks a decoded section `0x0D`: the section must hold exactly its ranges, and the list must satisfy the rules `HiddenRowRanges` checks. The bounds that need the final store are checked by the frame transaction.
private func hiddenRowRanges(_ decoded: ([GeneratedProtocol.HiddenRowRange], Int), sectionEnd: Int) throws -> HiddenRowRanges {
    let (ranges, next) = decoded
    guard next == sectionEnd,
          let hiddenRows = HiddenRowRanges(ranges: ranges.map { ($0.startRow, $0.rowCount) }) else {
        throw ProtocolDecodeError.malformed
    }
    return hiddenRows
}

private func decodeWindowRowSplices(data: Data, start: Int, end: Int) throws ->
    (UInt32, UInt32, [GUIWindowRowSplice]) {
    guard start + 12 <= end else { throw ProtocolDecodeError.malformed }
    let baseCount = try readU32(data, start)
    let resultCount = try readU32(data, start + 4)
    let spliceCount = Int(try readU32(data, start + 8))
    var pos = start + 12
    guard spliceCount <= (end - pos) / 12 else { throw ProtocolDecodeError.malformed }
    try FrameDecodeAccounting.reserve(.spliceEntries, spliceCount)
    var splices: [GUIWindowRowSplice] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, spliceCount)
    splices.reserveCapacity(spliceCount)
    var previousStart: UInt32?
    var previousEnd: UInt64 = 0
    var computedCount = Int64(baseCount)

    for _ in 0..<spliceCount {
        guard pos + 12 <= end else { throw ProtocolDecodeError.malformed }
        let spliceStart = try readU32(data, pos)
        let deleteCount = try readU32(data, pos + 4)
        let insertCount = Int(try readU32(data, pos + 8))
        pos += 12
        let deleteEnd = UInt64(spliceStart) + UInt64(deleteCount)
        guard deleteEnd <= UInt64(baseCount),
              previousStart.map({ spliceStart > $0 }) ?? true,
              UInt64(spliceStart) >= previousEnd,
              deleteCount > 0 || insertCount > 0,
              insertCount <= (end - pos) / 13 else {
            throw ProtocolDecodeError.malformed
        }

        try FrameDecodeAccounting.reserve(.locatorEntries, insertCount)
        var entries: [GUIWindowRowDeltaEntry] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, insertCount)
        entries.reserveCapacity(insertCount)
        for _ in 0..<insertCount {
            guard pos < end else { throw ProtocolDecodeError.malformed }
            let kind = data[pos]
            pos += 1
            switch kind {
            case 0:
                guard pos + 12 <= end else { throw ProtocolDecodeError.malformed }
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                entries.append(.reference(
                    rowId: try readU64(data, pos),
                    contentHash: try readU32(data, pos + 8)
                ))
                pos += 12
            case 1:
                try FrameDecodeAccounting.reserve(.rows, 1)
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                entries.append(.full(try decodeWindowContentRow(data: data, pos: &pos, end: end)))
            default:
                throw ProtocolDecodeError.malformed
            }
        }
        previousStart = spliceStart
        previousEnd = deleteEnd
        computedCount = computedCount - Int64(deleteCount) + Int64(insertCount)
        guard computedCount >= 0, computedCount <= Int64(UInt32.max) else {
            throw ProtocolDecodeError.malformed
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        splices.append(GUIWindowRowSplice(
            startIndex: spliceStart, deleteCount: deleteCount, insertEntries: entries
        ))
    }

    guard pos == end, computedCount == Int64(resultCount) else {
        throw ProtocolDecodeError.malformed
    }
    return (baseCount, resultCount, splices)
}

private func decodeWindowDeltaRows(data: Data, start: Int, end: Int) throws -> [GUIWindowRowDeltaEntry] {
    guard start + 4 <= end else { throw ProtocolDecodeError.malformed }
    let rowCount = Int(try readU32(data, start))
    var pos = start + 4
    guard rowCount <= (end - pos) / 13 else { throw ProtocolDecodeError.malformed }
    try FrameDecodeAccounting.reserve(.locatorEntries, rowCount)
    var rows: [GUIWindowRowDeltaEntry] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, rowCount)
    rows.reserveCapacity(rowCount)

    for _ in 0..<rowCount {
        guard pos + 1 <= end else { throw ProtocolDecodeError.malformed }
        let entryKind = data[pos]
        pos += 1

        switch entryKind {
        case 0:
            guard pos + 12 <= end else { throw ProtocolDecodeError.malformed }
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            rows.append(.reference(rowId: try readU64(data, pos), contentHash: try readU32(data, pos + 8)))
            pos += 12
        case 1:
            try FrameDecodeAccounting.reserve(.rows, 1)
            let row = try decodeWindowContentRow(data: data, pos: &pos, end: end)
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            rows.append(.full(row))
        default:
            throw ProtocolDecodeError.malformed
        }
    }

    guard pos == end else { throw ProtocolDecodeError.malformed }
    return rows
}

private func decodeWindowContentRows(data: Data, start: Int, end: Int) throws -> [GUIVisualRow] {
    guard start + 4 <= end else { throw ProtocolDecodeError.malformed }
    let rowCount = Int(try readU32(data, start))
    var pos = start + 4
    // The smallest row is its 25-byte fixed header plus a 2-byte span count and a 2-byte inline object count.
    guard rowCount <= (end - pos) / 29 else { throw ProtocolDecodeError.malformed }
    // Resolve the accounting builder once for the section instead of once per reservation.
    let usage = FrameDecodeAccounting.currentUsage
    try usage?.reserve(.rows, rowCount)
    try usage?.reserve(.locatorEntries, rowCount)
    var rows: [GUIVisualRow] = []
    try usage?.reserve(.arrayEntries, rowCount)
    rows.reserveCapacity(rowCount)

    try withWindowRowBytes(data, end: end, usage: usage) { reader in
        for _ in 0..<rowCount {
            let row = try reader.row(at: &pos, end: end)
            try usage?.reserve(.arrayEntries, 1)
            rows.append(row)
        }
    }

    guard pos == end else { throw ProtocolDecodeError.malformed }
    return rows
}

/// Decodes one row of a rows delta or row splice entry.
private func decodeWindowContentRow(data: Data, pos: inout Int, end: Int) throws -> GUIVisualRow {
    try withWindowRowBytes(data, end: end, usage: FrameDecodeAccounting.currentUsage) { reader in
        try reader.row(at: &pos, end: end)
    }
}

/// Lends a row reader over the packet bytes. `end` is the end of a validated section, so it never exceeds the packet; the guard keeps an unchecked read impossible if a caller ever breaks that.
private func withWindowRowBytes<Result>(
    _ data: Data, end: Int, usage: FrameResourceUsageBuilder?,
    _ body: (WindowRowBytes) throws -> Result
) throws -> Result {
    guard end <= data.endIndex else {
        throw ProtocolDecodeError.outOfBounds(offset: data.endIndex, required: end - data.endIndex, remaining: 0)
    }
    return try data.withUnsafeBytes { raw in
        try raw.withMemoryRebound(to: UInt8.self) { bytes in
            try body(WindowRowBytes(bytes: bytes, startIndex: data.startIndex, usage: usage))
        }
    }
}

/// Reads window-content rows straight from the packet bytes (#3906).
///
/// Every read is covered by an explicit guard against the section `end`, which throws `ProtocolDecodeError.malformed` exactly where the `Data` helpers did. Reservations happen in the same order and amounts as through `FrameDecodeAccounting.reserve`, but through a builder the caller resolved once.
private struct WindowRowBytes {
    let bytes: UnsafeBufferPointer<UInt8>
    /// Packet index of `bytes[0]`.
    let startIndex: Int
    let usage: FrameResourceUsageBuilder?

    func row(at pos: inout Int, end: Int) throws -> GUIVisualRow {
        guard pos + 25 <= end else { throw ProtocolDecodeError.malformed }
        guard let rowType = GUIVisualRowType(rawValue: u8(pos)) else { throw ProtocolDecodeError.malformed }
        let rowId = u64(pos + 1)
        let bufLine = u32(pos + 9)
        let contentHash = u32(pos + 13)
        let sourceLines = u32(pos + 17)
        let textLen = Int(u32(pos + 21))
        pos += 25

        guard let kind = GUIVisualRow.Kind(rowType: rowType, sourceLines: sourceLines) else {
            throw ProtocolDecodeError.rowSourceLineMismatch(rowType: rowType, sourceLines: sourceLines)
        }

        guard pos + textLen <= end else { throw ProtocolDecodeError.malformed }
        let text = try self.text(at: pos, count: textLen)
        pos += textLen

        guard pos + 2 <= end else { throw ProtocolDecodeError.malformed }
        let spanCount = Int(u16(pos))
        pos += 2

        try usage?.reserve(.spans, spanCount)
        var spans: [GUIHighlightSpan] = []
        try usage?.reserve(.arrayEntries, spanCount)
        spans.reserveCapacity(spanCount)

        for _ in 0..<spanCount {
            guard pos + 13 <= end else { throw ProtocolDecodeError.malformed }
            try usage?.reserve(.arrayEntries, 1)
            spans.append(span(at: pos))
            pos += 13
        }

        guard pos + 2 <= end else { throw ProtocolDecodeError.malformed }
        let objectCount = Int(u16(pos))
        pos += 2
        try usage?.reserve(.arrayEntries, objectCount)
        var inlineObjects: [GUIInlineObject] = []
        inlineObjects.reserveCapacity(objectCount)

        for _ in 0..<objectCount {
            // start_col(2) end_col(2) kind(1) object_id(4) label_len(2)
            guard pos + 11 <= end else { throw ProtocolDecodeError.malformed }
            let startCol = u16(pos)
            let endCol = u16(pos + 2)
            let kindByte = u8(pos + 4)
            let objectId = u32(pos + 5)
            let labelLen = Int(u16(pos + 9))
            pos += 11
            guard pos + labelLen <= end else { throw ProtocolDecodeError.malformed }
            let label = try self.text(at: pos, count: labelLen)
            pos += labelLen
            guard pos + 2 <= end else { throw ProtocolDecodeError.malformed }
            let spokenLen = Int(u16(pos))
            pos += 2
            guard pos + spokenLen <= end else { throw ProtocolDecodeError.malformed }
            let accessibilityLabel = try self.text(at: pos, count: spokenLen)
            pos += spokenLen
            // An object kind this frontend does not know is skipped: its label is still in the row text.
            guard let objectKind = GUIInlineObject.Kind(rawValue: kindByte), startCol < endCol else { continue }
            inlineObjects.append(GUIInlineObject(
                startCol: startCol, endCol: endCol, kind: objectKind, objectId: objectId, label: label,
                accessibilityLabel: accessibilityLabel
            ))
        }

        return GUIVisualRow(
            kind: kind, rowId: rowId, bufLine: bufLine, contentHash: contentHash, text: text, spans: spans,
            inlineObjects: inlineObjects
        )
    }

    /// Row text, with the result the previous `String(bytes:encoding: .utf8)` decode gave: one leading byte order mark is dropped, and invalid UTF-8 becomes an empty row. The wire bytes are reserved first either way.
    private func text(at pos: Int, count: Int) throws -> String {
        try usage?.reserve(.ownedUTF8Bytes, count)
        var lower = pos - startIndex
        let upper = lower + count
        if count >= 3, bytes[lower] == 0xEF, bytes[lower + 1] == 0xBB, bytes[lower + 2] == 0xBF {
            lower += 3
        }
        let utf8 = UnsafeBufferPointer(rebasing: bytes[lower..<upper])
        return String(validating: utf8, as: UTF8.self) ?? ""
    }

    private func span(at pos: Int) -> GUIHighlightSpan {
        let startCol: UInt16 = u16(pos)
        let endCol: UInt16 = u16(pos + 2)
        let fg: UInt32 = u24(pos + 4)
        let bg: UInt32 = u24(pos + 7)
        return GUIHighlightSpan(
            startCol: startCol, endCol: endCol, fg: fg, bg: bg,
            attrs: u8(pos + 10), fontWeight: u8(pos + 11), fontId: u8(pos + 12)
        )
    }

    private func u8(_ pos: Int) -> UInt8 {
        bytes[pos - startIndex]
    }

    private func u16(_ pos: Int) -> UInt16 {
        let high = UInt16(u8(pos)) << 8
        return high | UInt16(u8(pos + 1))
    }

    private func u24(_ pos: Int) -> UInt32 {
        let high = UInt32(u8(pos)) << 16
        let middle = UInt32(u8(pos + 1)) << 8
        return high | middle | UInt32(u8(pos + 2))
    }

    private func u32(_ pos: Int) -> UInt32 {
        let high = UInt32(u16(pos)) << 16
        return high | UInt32(u16(pos + 2))
    }

    private func u64(_ pos: Int) -> UInt64 {
        let high = UInt64(u32(pos)) << 32
        return high | UInt64(u32(pos + 4))
    }
}

private func validatedScrollPresentation(_ presentation: GUIScrollPresentation?, windowId: UInt16, contentEpoch: UInt32) throws -> GUIScrollPresentation? {
    guard let presentation else { return nil }
    guard presentation.belongsTo(windowId: windowId, contentEpoch: contentEpoch) else {
        throw ProtocolDecodeError.malformed
    }
    return presentation
}

private func decodeAuthoredGutterRegions(
    data: Data, start: Int, end: Int, into regions: inout [Wire.AuthoredGutterRegion]
) throws {
    let width = 21
    guard start + 2 <= end else { throw ProtocolDecodeError.malformed }
    let count = Int(try readU16(data, start))
    guard end - start - 2 == count * width else { throw ProtocolDecodeError.malformed }
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    for index in 0..<count {
        let pos = start + 2 + index * width
        guard let role = Wire.AuthoredGutterRole(rawValue: data[pos]) else {
            throw ProtocolDecodeError.malformed
        }
        let unit = try readU64(data, pos + 1)
        let first = try readU32(data, pos + 9)
        let column = try readU32(data, pos + 13)
        let last = try readU32(data, pos + 17)
        guard first <= last, (role == .kept || role == .you || role == .shared) == (unit == 0),
              role != .deletion || first == last else { throw ProtocolDecodeError.malformed }
        regions.append(Wire.AuthoredGutterRegion(
            role: role, unit: unit, firstLine: first, firstColumn: column, lastLine: last
        ))
    }
}

private func decodeGutterEntries(data: Data, start: Int, end: Int, strict: Bool) throws -> [Wire.GutterEntry] {
    guard start + 2 <= end else { throw ProtocolDecodeError.malformed }
    let count = Int(try readU16(data, start))
    var entries: [Wire.GutterEntry] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    entries.reserveCapacity(count)
    var pos = start + 2

    for _ in 0..<count {
        guard pos + 10 <= end else { throw ProtocolDecodeError.malformed }
        let rawDisplayType = data[pos + 4]
        let rawSignType = data[pos + 5]
        guard !strict || (
            Wire.GutterDisplayType(rawValue: rawDisplayType) != nil &&
                Wire.GutterSignType(rawValue: rawSignType) != nil
        ) else { throw ProtocolDecodeError.malformed }
        let displayType = Wire.GutterDisplayType(rawValue: rawDisplayType) ?? .normal
        let signType = Wire.GutterSignType(rawValue: rawSignType) ?? .none
        let bufferLine = try readU32(data, pos)
        let rawFoldEndLine = try readU32(data, pos + 6)
        let foldEndLine: UInt32? = rawFoldEndLine == UInt32.max ? nil : rawFoldEndLine
        pos += 10

        let entry: Wire.GutterEntry
        if signType == .annotation {
            guard pos + 4 <= end else { throw ProtocolDecodeError.malformed }
            let foreground = try readU24(data, pos)
            let textLength = Int(data[pos + 3])
            pos += 4
            guard pos + textLength <= end else { throw ProtocolDecodeError.malformed }
            let decodedText = try decodeUTF8(data[pos..<(pos + textLength)])
            guard !strict || decodedText != nil else { throw ProtocolDecodeError.malformed }
            let text = decodedText ?? ""
            pos += textLength
            entry = Wire.GutterEntry(
                bufLine: bufferLine, displayType: displayType, signType: signType,
                foldEndLine: foldEndLine, signFg: foreground, signText: text
            )
        } else {
            entry = Wire.GutterEntry(
                bufLine: bufferLine, displayType: displayType,
                signType: signType, foldEndLine: foldEndLine
            )
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        entries.append(entry)
    }

    guard !strict || pos == end else { throw ProtocolDecodeError.malformed }
    return entries
}

private func decodeScrollPresentation(data: Data, start: Int, end: Int) throws -> GUIScrollPresentation {
    guard start + 65 == end else { throw ProtocolDecodeError.malformed }

    return GUIScrollPresentation(
        windowId: try readU16(data, start),
        resetRequired: data[start + 2] & 0x01 != 0,
        anchorTop: try readU32(data, start + 3),
        anchorLeft: try readU16(data, start + 7),
        anchorVisualRowOffset: try readU16(data, start + 9),
        visibleStartLine: try readU32(data, start + 11),
        visibleEndLine: try readU32(data, start + 15),
        overscanStartLine: try readU32(data, start + 19),
        overscanEndLine: try readU32(data, start + 23),
        contentEpoch: try readU32(data, start + 27),
        layoutGeneration: try readU32(data, start + 31),
        scrollSeq: try readU32(data, start + 35),
        isWrapped: data[start + 2] & 0x02 != 0,
        canPanHorizontally: data[start + 2] & 0x04 != 0,
        horizontalPanAck: try readU32(data, start + 39),
        horizontalPanLimit: try readU16(data, start + 43),
        scrollAck: try readU32(data, start + 45),
        authoritativeScrollSeq: try readU32(data, start + 49),
        foldGeneration: try readU32(data, start + 53),
        bufferSequence: try readU64(data, start + 57)
    )
}

private func decodePaneGeometry(data: Data, start: Int, end: Int) throws -> GUIPaneGeometry {
    var pos = start
    guard pos + 2 <= end else { throw ProtocolDecodeError.malformed }
    let windowId = try readU16(data, pos)
    pos += 2

    let totalRect = try readCellRect(data, pos, end)
    pos += 8
    let contentRect = try readCellRect(data, pos, end)
    pos += 8
    let textRect = try readCellRect(data, pos, end)
    pos += 8
    let gutterRect = try readCellRect(data, pos, end)
    pos += 8
    let clipRect = try readCellRect(data, pos, end)
    pos += 8

    guard pos + 22 <= end else { throw ProtocolDecodeError.malformed }
    let viewport = GUIViewportSummary(
        top: try readU32(data, pos),
        left: try readU16(data, pos + 4),
        rows: try readU16(data, pos + 6),
        cols: try readU16(data, pos + 8),
        totalLines: try readU32(data, pos + 10),
        visualRowOffset: try readU32(data, pos + 14),
        totalVisualRows: try readU32(data, pos + 18)
    )
    pos += 22

    guard pos + 5 <= end else { throw ProtocolDecodeError.malformed }
    let metrics = GUIGutterMetrics(lineNumberWidth: try readU16(data, pos), signColWidth: try readU16(data, pos + 2))
    let hitCount = Int(data[pos + 4])
    pos += 5

    var hitRegions: [GUIHitRegion] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, hitCount)
    hitRegions.reserveCapacity(hitCount)
    for _ in 0..<hitCount {
        guard pos + 11 <= end else { throw ProtocolDecodeError.malformed }
        let kind = GUIHitRegion.Kind(rawValue: data[pos]) ?? .text
        let rect = try readCellRect(data, pos + 1, end)
        let regionWindowId = try readU16(data, pos + 9)
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        hitRegions.append(GUIHitRegion(kind: kind, rect: rect, windowId: regionWindowId))
        pos += 11
    }

    return GUIPaneGeometry(
        windowId: windowId,
        totalRect: totalRect,
        contentRect: contentRect,
        textRect: textRect,
        gutterRect: gutterRect,
        clipRect: clipRect,
        viewport: viewport,
        gutterMetrics: metrics,
        hitRegions: hitRegions
    )
}
