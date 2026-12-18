import Foundation

func decodeGUIConfigStateCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU16(data, rest))
    let payloadStart = rest + 2
    guard data.count >= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    let state = try decodeConfigState(data: data, start: payloadStart, end: payloadStart + payloadLen)
    return (.guiConfigState(state), 1 + 2 + payloadLen)
}

func decodeGUIMenuBarCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU16(data, rest))
    let payloadStart = rest + 2
    let end = payloadStart + payloadLen
    guard data.count >= end, payloadLen >= 2 else { throw ProtocolDecodeError.malformed }
    let count = Int(try readU16(data, payloadStart))
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    var items: [Wire.MenuBarItem] = []
    items.reserveCapacity(count)
    var pos = payloadStart + 2
    do {
        for _ in 0..<count {
            let (item, next) = try GeneratedProtocol.decodeMenuBarItem(data, pos, end)
            items.append(Wire.MenuBarItem(path: item.path, label: item.label, section: item.section, kind: item.kind,
                                          command: item.command, platformKey: item.platformKey))
            pos = next
        }
    } catch let error as FrameResourceError {
        throw error
    } catch {
        throw ProtocolDecodeError.malformed
    }
    return (.guiMenuBar(items), 1 + 2 + payloadLen)
}

func decodeGUINotificationsCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU16(data, rest))
    let payloadStart = rest + 2
    guard data.count >= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    let notifications = try decodeNotifications(data: data, start: payloadStart, end: payloadStart + payloadLen)
    return (.guiNotifications(notifications), 1 + 2 + payloadLen)
}

func decodeGUIEmptyStateCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // len16 framed project home (#4056). Payload: version(1), 0 meaning hidden. When visible
    // (version 2): title, path, status, note (string16 each), focused_id:string8,
    // section_count(1), then per section: section_id(1), title:string8, empty:string16,
    // item_count(1), then per item: kind(1), id:string8, label:string16, detail:string16,
    // meta:string16, jump_key:string8, chord:string8, icon:string8, icon_color(u32 0xRRGGBB),
    // state:string8.
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU16(data, rest))
    let payloadStart = rest + 2
    let payloadEnd = payloadStart + payloadLen
    guard data.count >= payloadEnd, payloadLen >= 1 else { throw ProtocolDecodeError.malformed }
    var pos = payloadStart
    let visible = data[pos] != 0
    pos += 1
    guard visible else {
        return (.guiEmptyState(visible: false, header: Wire.EmptyStateHeader(), focusedId: "", sections: []), 1 + 2 + payloadLen)
    }
    let header = Wire.EmptyStateHeader(
        title: try readString16(data: data, pos: &pos, end: payloadEnd),
        path: try readString16(data: data, pos: &pos, end: payloadEnd),
        status: try readString16(data: data, pos: &pos, end: payloadEnd),
        note: try readString16(data: data, pos: &pos, end: payloadEnd)
    )
    let esFocusedId = try readString8(data: data, pos: &pos, end: payloadEnd)
    guard pos + 1 <= payloadEnd else { throw ProtocolDecodeError.malformed }
    let esSectionCount = Int(data[pos])
    pos += 1
    var esSections: [Wire.EmptyStateSection] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, esSectionCount)
    esSections.reserveCapacity(esSectionCount)
    for _ in 0..<esSectionCount {
        guard pos + 1 <= payloadEnd else { throw ProtocolDecodeError.malformed }
        let sectionId = data[pos]
        pos += 1
        let title = try readString8(data: data, pos: &pos, end: payloadEnd)
        let empty = try readString16(data: data, pos: &pos, end: payloadEnd)
        guard pos + 1 <= payloadEnd else { throw ProtocolDecodeError.malformed }
        let itemCount = Int(data[pos])
        pos += 1
        var items: [Wire.EmptyStateItem] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, itemCount)
        items.reserveCapacity(itemCount)
        for _ in 0..<itemCount {
            guard pos + 1 <= payloadEnd else { throw ProtocolDecodeError.malformed }
            let kind = data[pos]
            pos += 1
            let itemId = try readString8(data: data, pos: &pos, end: payloadEnd)
            let label = try readString16(data: data, pos: &pos, end: payloadEnd)
            let detail = try readString16(data: data, pos: &pos, end: payloadEnd)
            let meta = try readString16(data: data, pos: &pos, end: payloadEnd)
            let jumpKey = try readString8(data: data, pos: &pos, end: payloadEnd)
            let chord = try readString8(data: data, pos: &pos, end: payloadEnd)
            let icon = try readString8(data: data, pos: &pos, end: payloadEnd)
            guard pos + 4 <= payloadEnd else { throw ProtocolDecodeError.malformed }
            let iconColor = try readU32(data, pos)
            pos += 4
            let state = try readString8(data: data, pos: &pos, end: payloadEnd)
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            items.append(Wire.EmptyStateItem(kind: kind, id: itemId, label: label, detail: detail, jumpKey: jumpKey, chord: chord, icon: icon, iconColorRGB: iconColor, meta: meta, state: state))
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        esSections.append(Wire.EmptyStateSection(sectionId: sectionId, title: title, items: items, empty: empty))
    }
    return (.guiEmptyState(visible: true, header: header, focusedId: esFocusedId, sections: esSections), 1 + 2 + payloadLen)
}

func decodeGUIThemeCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // count:1, then count × (slot_id:1, r:1, g:1, b:1)
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let count = Int(data[rest])
    guard data.count >= rest + 1 + count * 4 else { throw ProtocolDecodeError.malformed }
    var slots: [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    slots.reserveCapacity(count)
    for i in 0..<count {
        let base = rest + 1 + i * 4
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        slots.append((data[base], data[base + 1], data[base + 2], data[base + 3]))
    }
    return (.guiTheme(slots: slots), 1 + 1 + count * 4)
}

func decodeGUIDiagnosticsDrawerCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU32(data, rest))
    let start = rest + 4
    let end = start + payloadLength
    guard end <= data.count else { throw ProtocolDecodeError.malformed }
    let (fields, next) = try GeneratedProtocol.decodeGuiDiagnosticsDrawerFields(data, start, end)
    guard next == end, fields.replaceRows <= 1,
          fields.replaceRows != 0 || fields.rows.isEmpty else {
        throw ProtocolDecodeError.malformed
    }
    try FrameDecodeAccounting.reserve(.arrayEntries, fields.rows.count)
    var previousID: UInt64 = 0
    let rows = try fields.rows.map { row in
        guard row.id > previousID, (1...4).contains(row.severity) else {
            throw ProtocolDecodeError.malformed
        }
        previousID = row.id
        return Wire.DiagnosticDrawerRow(
            id: row.id, severity: row.severity, message: row.message,
            location: row.location, producer: row.producer
        )
    }
    let drawer = Wire.DiagnosticsDrawer(
        offer: fields.offer, focused: fields.focused != 0, selectedID: fields.selectedID,
        title: fields.title,
        hints: fields.hints.map { Wire.TasksDrawer.Hint(key: $0.key, label: $0.label) },
        empty: fields.empty.title.isEmpty ? nil : Wire.EmptyList(
            glyph: fields.empty.glyph, title: fields.empty.title, why: fields.empty.why,
            selected: fields.empty.selected,
            actions: fields.empty.actions.map {
                Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label)
            }
        ),
        replaceRows: fields.replaceRows != 0, rows: rows
    )
    return (.guiDiagnosticsDrawer(drawer), 5 + payloadLength)
}

func decodeGUIInstallOutputDrawerCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU32(data, rest))
    let start = rest + 4
    let end = start + payloadLength
    guard end <= data.count else { throw ProtocolDecodeError.malformed }
    let (fields, next) = try GeneratedProtocol.decodeGuiInstallOutputDrawerFields(data, start, end)
    try FrameDecodeAccounting.reserve(.arrayEntries, fields.lines.count)
    guard next == end, installOutputDrawerIsWellFormed(fields) else { throw ProtocolDecodeError.malformed }
    let hints = fields.hints.compactMap { hint in
        Wire.InstallOutputDrawer.Hint.Action(rawValue: hint.action.rawValue).map {
            Wire.InstallOutputDrawer.Hint(action: $0, key: hint.key, label: hint.label)
        }
    }
    let drawer = Wire.InstallOutputDrawer(
        offer: fields.offer, focused: fields.focused != 0, name: fields.name,
        stage: Wire.InstallOutputDrawer.Stage(rawValue: fields.stage.rawValue) ?? .waiting,
        stageLabel: fields.stageLabel, caption: fields.caption, hints: hints, follow: fields.follow != 0,
        selectedID: fields.selectedID, markedID: fields.markedID, replaceLines: fields.replaceLines != 0,
        firstRetainedID: fields.firstRetainedID,
        lines: try installOutputLines(data, start..<end, count: fields.lines.count)
    )
    return (.guiInstallOutputDrawer(drawer), 5 + payloadLength)
}

/// The drawer's lines read again with invalid UTF-8 drawn as U+FFFD, as 0xBA requires: a line is the bytes the
/// installer wrote, and the generated reader would blank a line that is not valid UTF-8. The generated reader has
/// already checked the framing and accounted for the bytes, so this only walks to the lines and decodes their text.
private func installOutputLines(_ data: Data, _ payload: Range<Int>, count: Int) throws -> [Wire.InstallOutputLine] {
    var cursor = try ByteCursor(data, range: payload)
    func skipString16() throws { _ = try cursor.readSlice(count: Int(try cursor.readUInt16())) }
    _ = try cursor.readSlice(count: 9) // offer, focused
    try skipString16() // name
    _ = try cursor.readUInt8() // stage
    try skipString16() // stage_label
    try skipString16() // caption
    for _ in 0..<Int(try cursor.readUInt8()) {
        _ = try cursor.readUInt8() // action
        _ = try cursor.readSlice(count: Int(try cursor.readUInt8())) // key
        try skipString16() // label
    }
    _ = try cursor.readSlice(count: 1 + 4 + 4 + 1 + 4) // follow, selected_id, marked_id, replace_lines, first_retained_id
    guard Int(try cursor.readUInt32()) == count else { throw ProtocolDecodeError.malformed }
    var lines: [Wire.InstallOutputLine] = []
    lines.reserveCapacity(count)
    for _ in 0..<count {
        let id = try cursor.readUInt32()
        let bytes = try cursor.readSlice(count: Int(try cursor.readUInt16()))
        lines.append(Wire.InstallOutputLine(id: id, text: String(decoding: bytes, as: UTF8.self)))
    }
    return lines
}

/// What one packet can be checked for on its own (docs/GUI_PROTOCOL.md 0xBA): flags are 0 or 1, the hidden drawer is
/// empty, a drawer has at most one close and one retry hint, and the lines are consecutive ids from 1 up, starting at
/// `first_retained_id` in a replacement. Whether an append continues the lines the frontend holds is the frame
/// transaction's check.
private func installOutputDrawerIsWellFormed(_ fields: GeneratedProtocol.GuiInstallOutputDrawerFields) -> Bool {
    guard fields.focused <= 1, fields.follow <= 1, fields.replaceLines <= 1, fields.lines.count <= 10_000 else {
        return false
    }
    if fields.offer == 0 {
        return fields.replaceLines == 1 && fields.focused == 0 && fields.name.isEmpty && fields.stage == .waiting
            && fields.stageLabel.isEmpty && fields.caption.isEmpty && fields.hints.isEmpty && fields.follow == 0
            && fields.selectedID == 0 && fields.markedID == 0 && fields.firstRetainedID == 0 && fields.lines.isEmpty
    }
    let actions = fields.hints.map(\.action)
    guard fields.firstRetainedID > 0, actions.count <= 2, Set(actions).count == actions.count,
          !actions.contains(.select),
          fields.markedID == 0 || fields.stage == .failed else {
        return false
    }
    guard let first = fields.lines.first else { return true }
    guard first.id >= fields.firstRetainedID,
          fields.replaceLines == 0 || first.id == fields.firstRetainedID else {
        return false
    }
    return zip(fields.lines, fields.lines.dropFirst()).allSatisfy { $0.id != .max && $1.id == $0.id + 1 }
}

func decodeGUIQuickfixDrawerCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU32(data, rest))
    let start = rest + 4
    let end = start + payloadLength
    guard end <= data.count else { throw ProtocolDecodeError.malformed }
    let (fields, next) = try GeneratedProtocol.decodeGuiQuickfixDrawerFields(data, start, end)
    guard next == end, fields.replaceRows <= 1,
          fields.replaceRows != 0 || fields.rows.isEmpty else {
        throw ProtocolDecodeError.malformed
    }
    try FrameDecodeAccounting.reserve(.arrayEntries, fields.rows.count)
    let rows = fields.rows.enumerated().map { index, row in
        Wire.QuickfixDrawerRow(id: UInt32(index + 1), location: row.location, text: row.text)
    }
    let drawer = Wire.QuickfixDrawer(
        offer: fields.offer, focused: fields.focused != 0, selectedID: fields.selectedID,
        currentID: fields.currentID, title: fields.title,
        hints: fields.hints.map { Wire.TasksDrawer.Hint(key: $0.key, label: $0.label) },
        replaceRows: fields.replaceRows != 0, rows: rows
    )
    return (.guiQuickfixDrawer(drawer), 5 + payloadLength)
}

func decodeGUIOutputDrawerCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    var header = try ByteCursor(data, range: rest..<data.endIndex)
    let length = Int(try header.readUInt32())
    let payload = try header.readSubcursor(count: length)
    let end = payload.offset + length
    let (fields, next) = try GeneratedProtocol.decodeGuiOutputDrawerFields(data, payload.offset, end)
    guard next == end, fields.focused <= 1, fields.follow <= 1, fields.replaceRows <= 1, fields.filtersChanged <= 1,
          fields.anchorID == 0 || (fields.follow == 0 && fields.anchorID >= fields.firstRetainedID),
          fields.offer != 0 || (fields.rows.isEmpty && fields.anchorID == 0 &&
                                fields.resumeGeneration == 0 && fields.scrollSequence == 0) else {
        throw ProtocolDecodeError.malformed
    }
    try FrameDecodeAccounting.reserve(.arrayEntries, fields.rows.count)
    var previousID: UInt32 = 0
    let rows = try fields.rows.map { row in
        guard row.id > previousID, row.id >= fields.firstRetainedID,
              row.level < 4, row.subsystem < 8, row.hasSource <= 1 else {
            throw ProtocolDecodeError.malformed
        }
        previousID = row.id
        return Wire.OutputDrawerRow(
            id: row.id, level: MessageLevel(rawValue: row.level), subsystem: MessageSubsystem(rawValue: row.subsystem),
            tsSecs: row.tsSecs, hasSource: row.hasSource != 0, text: row.text
        )
    }
    let drawer = Wire.OutputDrawer(
        offer: fields.offer, streamInstance: fields.streamInstance, focused: fields.focused != 0,
        title: fields.title, levelMask: fields.levelMask, subsystemMask: fields.subsystemMask,
        query: fields.query, selectedID: fields.selectedID, follow: fields.follow != 0,
        heightPercent: fields.heightPercent, replaceRows: fields.replaceRows != 0,
        firstRetainedID: fields.firstRetainedID, rows: rows,
        anchorID: fields.anchorID, resumeGeneration: fields.resumeGeneration, scrollSequence: fields.scrollSequence,
        levelLabel: fields.levelLabel, subsystemLabel: fields.subsystemLabel, filtersChanged: fields.filtersChanged != 0
    )
    return (.guiOutputDrawer(drawer), 5 + length)
}

func decodeGUIEditTimelineCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU16(data, rest))
    guard data.count >= rest + 2 + payloadLen, payloadLen >= 4 else {
        throw ProtocolDecodeError.malformed
    }
    let pStart = rest + 2
    let visible = data[pStart] != 0
    let viewingIndex = try readU16(data, pStart + 1)
    let entryCount = Int(data[pStart + 3])
    var entries: [Wire.TimelineEntry] = []
    var ePos = pStart + 4
    for _ in 0..<entryCount {
        guard ePos + 2 <= pStart + payloadLen else { break }
        let idx = data[ePos]
        let nameLen = Int(data[ePos + 1])
        ePos += 2
        guard ePos + nameLen + 4 <= pStart + payloadLen else { break }
        let toolName = try decodeUTF8(data[ePos..<(ePos + nameLen)]) ?? ""
        ePos += nameLen
        let tsDelta = try readU32(data, ePos)
        ePos += 4
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        entries.append(Wire.TimelineEntry(entryID: "", index: idx, toolName: toolName, timestampDelta: tsDelta))
    }
    var files: [Wire.TimelineFile] = []
    if ePos < pStart + payloadLen {
        let fileCount = Int(data[ePos])
        ePos += 1
        try FrameDecodeAccounting.reserve(.arrayEntries, fileCount)
        files.reserveCapacity(fileCount)

        for _ in 0..<fileCount {
            guard ePos + 2 <= pStart + payloadLen else { break }
            let pathLen = Int(try readU16(data, ePos))
            guard ePos + 2 + pathLen + 10 <= pStart + payloadLen else { break }
            let pathStart = ePos + 2
            let path = try decodeUTF8(data[pathStart..<(pathStart + pathLen)]) ?? ""
            ePos = pathStart + pathLen
            let entryCount = data[ePos]
            let linesAdded = try readU32(data, ePos + 1)
            let linesRemoved = try readU32(data, ePos + 5)
            let reviewStatus = data[ePos + 9]
            ePos += 10
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            files.append(Wire.TimelineFile(path: path, entryCount: entryCount, linesAdded: linesAdded, linesRemoved: linesRemoved, reviewStatus: reviewStatus))
        }
    }
    var generation: UInt32 = 0
    if visible {
        guard entries.count == entryCount, ePos + 4 <= pStart + payloadLen else {
            throw ProtocolDecodeError.malformed
        }
        generation = try readU32(data, ePos)
        ePos += 4
        for index in entries.indices {
            guard ePos + 2 <= pStart + payloadLen else { throw ProtocolDecodeError.malformed }
            let idLength = Int(try readU16(data, ePos))
            ePos += 2
            guard ePos + idLength <= pStart + payloadLen else { throw ProtocolDecodeError.malformed }
            entries[index].entryID = try decodeUTF8(data[ePos..<(ePos + idLength)]) ?? ""
            ePos += idLength
        }
    }
    return (.guiEditTimeline(visible: visible, viewingIndex: viewingIndex, entries: entries, files: files, generation: generation), 1 + 2 + payloadLen)
}

func decodeGUIExtensionOverlayCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let eoPayloadLen = Int(try readU16(data, rest))
    guard data.count >= rest + 2 + eoPayloadLen, eoPayloadLen >= 1 else {
        throw ProtocolDecodeError.malformed
    }
    let eoStart = rest + 2
    let eoCount = Int(data[eoStart])
    var eoEntries: [Wire.ExtensionOverlayEntry] = []
    var eoPos = eoStart + 1
    let eoEnd = eoStart + eoPayloadLen
    for _ in 0..<eoCount {
        guard eoPos + 1 <= eoEnd else { break }
        let extNameLen = Int(data[eoPos]); eoPos += 1
        guard eoPos + extNameLen + 1 <= eoEnd else { break }
        let extName = try decodeUTF8(data[eoPos..<(eoPos + extNameLen)]) ?? ""
        eoPos += extNameLen
        let oidLen = Int(data[eoPos]); eoPos += 1
        guard eoPos + oidLen + 11 <= eoEnd else { break }
        let oid = try decodeUTF8(data[eoPos..<(eoPos + oidLen)]) ?? ""
        eoPos += oidLen
        let winId = try readU16(data, eoPos)
        let row = try readU16(data, eoPos + 2)
        let col = try readU16(data, eoPos + 4)
        let shape = data[eoPos + 6]
        let cr = data[eoPos + 7]
        let cg = data[eoPos + 8]
        let cb = data[eoPos + 9]
        let opacity = data[eoPos + 10]
        eoPos += 11
        guard eoPos + 2 <= eoEnd else { break }
        let contentLen = Int(try readU16(data, eoPos)); eoPos += 2
        guard eoPos + contentLen <= eoEnd else { break }
        let content = try decodeUTF8(data[eoPos..<(eoPos + contentLen)]) ?? ""
        eoPos += contentLen
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        eoEntries.append(Wire.ExtensionOverlayEntry(
            extensionName: extName, overlayID: oid, windowID: winId,
            row: row, col: col, shape: shape,
            colorR: cr, colorG: cg, colorB: cb, opacity: opacity,
            content: content
        ))
    }
    return (.guiExtensionOverlay(eoEntries), 1 + 2 + eoPayloadLen)
}

func decodeGUIExtensionPanelCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let epPayloadLen = Int(try readU16(data, rest))
    guard data.count >= rest + 2 + epPayloadLen, epPayloadLen >= 1 else {
        throw ProtocolDecodeError.malformed
    }
    let epStart = rest + 2
    let epEnd = epStart + epPayloadLen
    let panelCount = Int(data[epStart])
    var epPanels: [Wire.ExtensionPanelEntry] = []
    var epPos = epStart + 1
    for _ in 0..<panelCount {
        guard epPos + 1 <= epEnd else { break }
        let extLen = Int(data[epPos]); epPos += 1
        guard epPos + extLen <= epEnd else { break }
        let extName = try decodeUTF8(data[epPos..<(epPos + extLen)]) ?? ""
        epPos += extLen
        guard epPos + 1 <= epEnd else { break }
        let pidLen = Int(data[epPos]); epPos += 1
        guard epPos + pidLen <= epEnd else { break }
        let panelId = try decodeUTF8(data[epPos..<(epPos + pidLen)]) ?? ""
        epPos += pidLen
        guard epPos + 1 <= epEnd else { break }
        let titleLen = Int(data[epPos]); epPos += 1
        guard epPos + titleLen + 4 <= epEnd else { break }
        let title = try decodeUTF8(data[epPos..<(epPos + titleLen)]) ?? ""
        epPos += titleLen
        let pos = data[epPos]
        let sizeType = data[epPos + 1]
        let sizeVal = data[epPos + 2]
        let vis = data[epPos + 3] != 0
        epPos += 4
        guard epPos + 1 <= epEnd else { break }
        let blockCount = Int(data[epPos]); epPos += 1
        var blocks: [Wire.PanelContentBlock] = []
        for _ in 0..<blockCount {
            guard epPos + 1 <= epEnd else { break }
            let blockType = data[epPos]; epPos += 1
            switch blockType {
            case 0: // text
                guard epPos + 2 <= epEnd else { break }
                let tLen = Int(try readU16(data, epPos)); epPos += 2
                guard epPos + tLen <= epEnd else { break }
                let t = try decodeUTF8(data[epPos..<(epPos + tLen)]) ?? ""
                epPos += tLen
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                blocks.append(.text(t))
            case 1: // styled_text
                guard epPos + 1 <= epEnd else { break }
                let runCount = Int(data[epPos]); epPos += 1
                var runs: [(text: String, r: UInt8, g: UInt8, b: UInt8, bold: Bool, italic: Bool)] = []
                for _ in 0..<runCount {
                    guard epPos + 2 <= epEnd else { break }
                    let stLen = Int(try readU16(data, epPos)); epPos += 2
                    guard epPos + stLen + 5 <= epEnd else { break }
                    let stText = try decodeUTF8(data[epPos..<(epPos + stLen)]) ?? ""
                    epPos += stLen
                    let stR = data[epPos]; let stG = data[epPos + 1]; let stB = data[epPos + 2]
                    let stBold = data[epPos + 3] != 0; let stItalic = data[epPos + 4] != 0
                    epPos += 5
                    try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                    runs.append((text: stText, r: stR, g: stG, b: stB, bold: stBold, italic: stItalic))
                }
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                blocks.append(.styledText(runs: runs))
            case 2: // table
                guard epPos + 5 <= epEnd else { break }
                let colCount = Int(data[epPos])
                let rowCount = Int(try readU16(data, epPos + 1))
                let selected = try readU16(data, epPos + 3)
                epPos += 5
                var columns: [String] = []
                for _ in 0..<colCount {
                    guard epPos + 2 <= epEnd else { break }
                    let cLen = Int(try readU16(data, epPos)); epPos += 2
                    guard epPos + cLen <= epEnd else { break }
                    try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                    columns.append(try decodeUTF8(data[epPos..<(epPos + cLen)]) ?? "")
                    epPos += cLen
                }
                var rows: [[String]] = []
                for _ in 0..<rowCount {
                    var row: [String] = []
                    for _ in 0..<colCount {
                        guard epPos + 2 <= epEnd else { break }
                        let cellLen = Int(try readU16(data, epPos)); epPos += 2
                        guard epPos + cellLen <= epEnd else { break }
                        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                        row.append(try decodeUTF8(data[epPos..<(epPos + cellLen)]) ?? "")
                        epPos += cellLen
                    }
                    try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                    rows.append(row)
                }
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                blocks.append(.table(columns: columns, rows: rows, selected: selected))
            case 3: // key_value
                guard epPos + 1 <= epEnd else { break }
                let pairCount = Int(data[epPos]); epPos += 1
                var pairs: [(key: String, value: String)] = []
                for _ in 0..<pairCount {
                    guard epPos + 2 <= epEnd else { break }
                    let kLen = Int(try readU16(data, epPos)); epPos += 2
                    guard epPos + kLen + 2 <= epEnd else { break }
                    let k = try decodeUTF8(data[epPos..<(epPos + kLen)]) ?? ""
                    epPos += kLen
                    let vLen = Int(try readU16(data, epPos)); epPos += 2
                    guard epPos + vLen <= epEnd else { break }
                    let v = try decodeUTF8(data[epPos..<(epPos + vLen)]) ?? ""
                    epPos += vLen
                    try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                    pairs.append((key: k, value: v))
                }
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                blocks.append(.keyValue(pairs: pairs))
            case 4: // separator
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                blocks.append(.separator)
            case 5: // progress
                guard epPos + 4 <= epEnd else { break }
                let labelLen = Int(try readU16(data, epPos)); epPos += 2
                guard epPos + labelLen + 2 <= epEnd else { break }
                let label = try decodeUTF8(data[epPos..<(epPos + labelLen)]) ?? ""
                epPos += labelLen
                let pctInt = try readU16(data, epPos); epPos += 2
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                blocks.append(.progress(label: label, percent: Float(pctInt) / 100.0))
            case 6: // tree (length-prefixed, skip payload)
                guard epPos + 2 <= epEnd else { break }
                let treeLen = Int(try readU16(data, epPos)); epPos += 2
                guard epPos + treeLen <= epEnd else { break }
                epPos += treeLen
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                blocks.append(.unknown)
            default:
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                blocks.append(.unknown)
                break
            }
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        epPanels.append(Wire.ExtensionPanelEntry(
            extensionName: extName, panelID: panelId, title: title,
            position: pos, sizeType: sizeType, sizeValue: sizeVal,
            visible: vis, blocks: blocks
        ))
    }
    return (.guiExtensionPanel(epPanels), 1 + 2 + epPayloadLen)
}

func decodeGUIExtensionRuntimeCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU32(data, rest))
    let payloadStart = rest + 4
    let payloadEnd = payloadStart + payloadLen
    guard data.count >= payloadEnd else { throw ProtocolDecodeError.malformed }
    var pos = payloadStart
    let extensionID = try readString16(data: data, pos: &pos, end: payloadEnd)
    let channel = try readString16(data: data, pos: &pos, end: payloadEnd)
    let payload = data[pos..<payloadEnd]
    return (.guiExtensionRuntime(FrontendExtensionRuntimeMessage(extensionID: extensionID, channel: channel, payload: Data(payload))), 1 + 4 + payloadLen)
}

// MARK: - Notification decoder

private func decodeNotifications(data: Data, start: Int, end: Int) throws -> [Wire.EditorNotification] {
    var pos = start
    guard pos + 3 <= end else { throw ProtocolDecodeError.malformed }
    let version = data[pos]
    pos += 1
    guard version == 2 else { throw ProtocolDecodeError.malformed }

    let count = Int(try readU16(data, pos))
    pos += 2

    var notifications: [Wire.EditorNotification] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    notifications.reserveCapacity(count)

    for _ in 0..<count {
        let id = try readString16(data: data, pos: &pos, end: end)
        guard pos + 22 <= end else { throw ProtocolDecodeError.malformed }
        let level = data[pos]
        pos += 1
        let flags = data[pos]
        pos += 1
        let createdAt = try readU64(data, pos)
        pos += 8
        let updatedAt = try readU64(data, pos)
        pos += 8
        let rawAutoDismiss = try readU32(data, pos)
        pos += 4
        let title = try readString16(data: data, pos: &pos, end: end)
        let body = try readString16(data: data, pos: &pos, end: end)
        let source = try readString16(data: data, pos: &pos, end: end)

        guard pos + 3 <= end else { throw ProtocolDecodeError.malformed }
        let repeatCount = try readU16(data, pos)
        pos += 2
        let actionCount = Int(data[pos])
        pos += 1

        var actions: [Wire.NotificationAction] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, actionCount)
        actions.reserveCapacity(actionCount)
        for _ in 0..<actionCount {
            let actionId = try readString16(data: data, pos: &pos, end: end)
            let label = try readString16(data: data, pos: &pos, end: end)
            let key = try readString16(data: data, pos: &pos, end: end)
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            actions.append(Wire.NotificationAction(id: actionId, label: label, key: key))
        }

        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        notifications.append(Wire.EditorNotification(
            id: id,
            level: NotificationLevel(rawValue: level),
            flags: flags,
            createdAt: createdAt,
            updatedAt: updatedAt,
            autoDismissMs: rawAutoDismiss == UInt32.max ? nil : rawAutoDismiss,
            title: title,
            body: body,
            source: source,
            actions: actions,
            repeatCount: repeatCount
        ))
    }

    guard pos == end else { throw ProtocolDecodeError.malformed }
    return notifications
}

// MARK: - Config state decoder

private func decodeConfigState(data: Data, start: Int, end: Int) throws -> Wire.ConfigState {
    var pos = start
    guard pos + 2 <= end else { throw ProtocolDecodeError.malformed }
    let optionCount = Int(try readU16(data, pos))
    pos += 2

    var options: [String: SettingValue] = [:]
    for _ in 0..<optionCount {
        let key = try readString8(data: data, pos: &pos, end: end)
        let value = try readSettingValue(data: data, pos: &pos, end: end)
        options[key] = value
    }

    guard pos + 2 <= end else { throw ProtocolDecodeError.malformed }
    let previewCount = Int(try readU16(data, pos))
    pos += 2

    var previews: [Wire.ThemePreview] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, previewCount)
    previews.reserveCapacity(previewCount)
    for _ in 0..<previewCount {
        let name = try readString8(data: data, pos: &pos, end: end)
        let atom = try readString8(data: data, pos: &pos, end: end)
        guard pos + 9 <= end else { throw ProtocolDecodeError.malformed }
        let editorBg = try readU24(data, pos)
        let editorFg = try readU24(data, pos + 3)
        let accent = try readU24(data, pos + 6)
        pos += 9
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        previews.append(Wire.ThemePreview(name: name, atom: atom, editorBg: editorBg, editorFg: editorFg, accent: accent))
    }

    guard pos + 2 <= end else { throw ProtocolDecodeError.malformed }
    let bindingCount = Int(try readU16(data, pos))
    pos += 2

    var bindings: [Wire.KeybindingEntry] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, bindingCount)
    bindings.reserveCapacity(bindingCount)
    for _ in 0..<bindingCount {
        let mode = try readString8(data: data, pos: &pos, end: end)
        let key = try readString16(data: data, pos: &pos, end: end)
        let command = try readString16(data: data, pos: &pos, end: end)
        let description = try readString16(data: data, pos: &pos, end: end)
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        bindings.append(Wire.KeybindingEntry(mode: mode, key: key, command: command, description: description))
    }

    guard pos == end else { throw ProtocolDecodeError.malformed }
    return Wire.ConfigState(options: options, themePreviews: previews, keybindings: bindings)
}

private func readSettingValue(data: Data, pos: inout Int, end: Int) throws -> SettingValue {
    guard pos < end else { throw ProtocolDecodeError.malformed }
    let tag = data[pos]
    pos += 1

    switch tag {
    case SETTING_VALUE_BOOL:
        guard pos + 1 <= end else { throw ProtocolDecodeError.malformed }
        let enabled = data[pos] != 0
        pos += 1
        return .bool(enabled)
    case SETTING_VALUE_INT:
        guard pos + 4 <= end else { throw ProtocolDecodeError.malformed }
        let value = Int(Int32(bitPattern: try readU32(data, pos)))
        pos += 4
        return .int(value)
    case SETTING_VALUE_STRING:
        return .string(try readString16(data: data, pos: &pos, end: end))
    case SETTING_VALUE_ATOM:
        return .atom(try readString16(data: data, pos: &pos, end: end))
    case SETTING_VALUE_FLOAT:
        guard pos + 8 <= end else { throw ProtocolDecodeError.malformed }
        let bits = try readU64(data, pos)
        pos += 8
        return .float(Double(bitPattern: bits))
    default:
        throw ProtocolDecodeError.malformed
    }
}
