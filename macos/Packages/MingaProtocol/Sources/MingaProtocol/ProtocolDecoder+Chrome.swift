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

func decodeGUIFileTreeCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // Semantic file tree uses a 32-bit payload length because expanded project trees can exceed 64KB.
    // v1: opcode(1) + payload_len(4) + version(1) + tree_flags(1) + selected_id + root + tree_width(2) + row_count(2) + rows...
    // v2: adds tree_state(1) after tree_flags and error_reason after row_count.
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU32(data, rest))
    let payloadStart = rest + 4
    guard data.count >= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    guard payloadLen >= 6 else { throw ProtocolDecodeError.malformed }

    let version = data[payloadStart]
    let treeFlags = data[payloadStart + 1]
    var pos = payloadStart + 2
    let treeState: UInt8
    if version >= 2 {
        guard pos + 1 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        treeState = data[pos]
        pos += 1
    } else {
        treeState = legacyFileTreeState(treeFlags: treeFlags)
    }

    let generation: UInt32
    if version >= 4 {
        guard pos + 4 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        generation = try readU32(data, pos)
        pos += 4
    } else {
        generation = 0
    }

    guard pos + 2 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    let selectedIdLen = Int(try readU16(data, pos)); pos += 2
    guard pos + selectedIdLen <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    let selectedId = try decodeUTF8(data[pos..<(pos + selectedIdLen)]) ?? ""
    pos += selectedIdLen

    guard pos + 2 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    let rootLen = Int(try readU16(data, pos)); pos += 2
    guard pos + rootLen <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    let rootPath = try decodeUTF8(data[pos..<(pos + rootLen)]) ?? ""
    pos += rootLen

    guard pos + 4 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    let treeWidth = try readU16(data, pos); pos += 2
    let rowCount = Int(try readU16(data, pos)); pos += 2

    let errorReason: String
    if version >= 2 {
        guard pos + 2 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let errorReasonLen = Int(try readU16(data, pos)); pos += 2
        guard pos + errorReasonLen <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        errorReason = try decodeUTF8(data[pos..<(pos + errorReasonLen)]) ?? ""
        pos += errorReasonLen
    } else {
        errorReason = ""
    }

    var entries: [Wire.FileTreeEntry] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, rowCount)
    entries.reserveCapacity(rowCount)

    for _ in 0..<rowCount {
        guard pos + 17 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let pathHash = try readU32(data, pos); pos += 4
        let flags = try readU16(data, pos); pos += 2
        let depth = data[pos]; pos += 1
        let gitStatus = data[pos]; pos += 1
        let diagnosticErrorCount = try readU16(data, pos); pos += 2
        let diagnosticWarningCount = try readU16(data, pos); pos += 2
        let diagnosticInfoCount = try readU16(data, pos); pos += 2
        let diagnosticHintCount = try readU16(data, pos); pos += 2
        let guideCount = Int(data[pos]); pos += 1
        guard pos + guideCount <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        try FrameDecodeAccounting.reserve(.arrayEntries, guideCount)
        let guides = (0..<guideCount).map { index in data[pos + index] != 0 }
        pos += guideCount

        guard pos + 2 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let idLen = Int(try readU16(data, pos)); pos += 2
        guard pos + idLen <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let id = try decodeUTF8(data[pos..<(pos + idLen)]) ?? ""
        pos += idLen

        guard pos + 2 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let pathLen = Int(try readU16(data, pos)); pos += 2
        guard pos + pathLen <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let path = try decodeUTF8(data[pos..<(pos + pathLen)]) ?? ""
        pos += pathLen

        guard pos + 2 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let relPathLen = Int(try readU16(data, pos)); pos += 2
        guard pos + relPathLen <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let relPath = try decodeUTF8(data[pos..<(pos + relPathLen)]) ?? ""
        pos += relPathLen

        guard pos + 2 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let nameLen = Int(try readU16(data, pos)); pos += 2
        guard pos + nameLen <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let name = try decodeUTF8(data[pos..<(pos + nameLen)]) ?? ""
        pos += nameLen

        guard pos + 1 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let iconLen = Int(data[pos]); pos += 1
        guard pos + iconLen <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let icon = try decodeUTF8(data[pos..<(pos + iconLen)]) ?? ""
        pos += iconLen

        guard pos + 3 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let editingType = data[pos]; pos += 1
        let editingToken: UInt32
        if version >= 3 {
            guard pos + 4 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
            editingToken = try readU32(data, pos)
            pos += 4
        } else {
            editingToken = 0
        }
        let editingTextLen = Int(try readU16(data, pos)); pos += 2
        guard pos + editingTextLen <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let editingText = try decodeUTF8(data[pos..<(pos + editingTextLen)]) ?? ""
        pos += editingTextLen

        guard pos + 3 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let iconColorR = data[pos]; pos += 1
        let iconColorG = data[pos]; pos += 1
        let iconColorB = data[pos]; pos += 1

        guard pos + 1 <= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
        let heatLevel = data[pos]; pos += 1

        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        entries.append(Wire.FileTreeEntry(
            pathHash: pathHash,
            id: id,
            path: path,
            isDir: flags & 0x0001 != 0,
            isExpanded: flags & 0x0002 != 0,
            isSelected: flags & 0x0004 != 0,
            isFocused: flags & 0x0008 != 0,
            isActive: flags & 0x0010 != 0,
            isDirty: flags & 0x0020 != 0,
            isEditing: flags & 0x0040 != 0,
            isLastChild: flags & 0x0080 != 0,
            depth: depth,
            gitStatus: gitStatus,
            diagnosticErrorCount: diagnosticErrorCount,
            diagnosticWarningCount: diagnosticWarningCount,
            diagnosticInfoCount: diagnosticInfoCount,
            diagnosticHintCount: diagnosticHintCount,
            guides: guides,
            icon: icon,
            iconColorR: iconColorR,
            iconColorG: iconColorG,
            iconColorB: iconColorB,
            name: name,
            relPath: relPath,
            editingType: editingType,
            editingText: editingText,
            editingToken: editingToken,
            heatLevel: heatLevel
        ))
    }

    // An empty folder carries its empty list and a separate actionable close hint.
    var empty: Wire.EmptyList? = nil
    if treeState == 2, entries.isEmpty, pos < payloadStart + payloadLen {
        guard let (decoded, next) = try? GeneratedProtocol.decodeEmptyList(data, pos, payloadStart + payloadLen) else {
            throw ProtocolDecodeError.malformed
        }
        empty = Wire.EmptyList(
            glyph: decoded.glyph, title: decoded.title, why: decoded.why, selected: decoded.selected,
            actions: decoded.actions.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) }
        )
        pos = next
    }
    var closeHint: Wire.EmptyListAction? = nil
    if empty != nil, pos < payloadStart + payloadLen {
        let (hint, next) = try GeneratedProtocol.decodeEmptyListAction(data, pos, payloadStart + payloadLen)
        closeHint = Wire.EmptyListAction(id: hint.id, key: hint.key, label: hint.label)
        pos = next
    }

    guard pos == payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    return (.guiFileTree(version: version, treeFlags: treeFlags, treeState: treeState, generation: generation, selectedId: selectedId, treeWidth: treeWidth, rootPath: rootPath, errorReason: errorReason, entries: entries, empty: empty, closeHint: closeHint), 5 + payloadLen)
}

func decodeGUIObservatoryCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU32(data, rest))
    let payloadStart = rest + 4
    guard data.count >= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    let payloadEnd = payloadStart + payloadLen
    var pos = payloadStart
    var visible = false
    var nodeCount: UInt16 = 0
    var nodeEntries: [Wire.ObservatoryNode] = []
    var sparklinesByPid: [String: [Float]] = [:]

    while pos < payloadEnd {
        let section = try readSection16(data, at: pos, containingEnd: payloadEnd)
        let sectionId = section.id
        let sectionLen = section.end - section.start
        let sectionStart = section.start
        let sectionEnd = section.end

        switch sectionId {
        case 0x01:
            guard sectionLen >= 3 else { break }
            visible = data[sectionStart] != 0
            nodeCount = try readU16(data, sectionStart + 1)

        case 0x02:
            var nodePos = sectionStart
            while nodePos < sectionEnd {
                guard nodePos + 1 <= sectionEnd else { throw ProtocolDecodeError.malformed }
                let pidLen = Int(data[nodePos]); nodePos += 1
                guard nodePos + pidLen + 1 <= sectionEnd else { throw ProtocolDecodeError.malformed }
                let pid = try decodeUTF8(data[nodePos..<(nodePos + pidLen)]) ?? ""
                nodePos += pidLen
                let parentLen = Int(data[nodePos]); nodePos += 1
                guard nodePos + parentLen + 2 <= sectionEnd else { throw ProtocolDecodeError.malformed }
                let parentPid = try decodeUTF8(data[nodePos..<(nodePos + parentLen)]) ?? ""
                nodePos += parentLen
                let nameLen = Int(try readU16(data, nodePos)); nodePos += 2
                guard nodePos + nameLen + 12 <= sectionEnd else { throw ProtocolDecodeError.malformed }
                let name = try decodeUTF8(data[nodePos..<(nodePos + nameLen)]) ?? ""
                nodePos += nameLen
                let processClass = data[nodePos]; nodePos += 1
                let depth = data[nodePos]; nodePos += 1
                let memory = try readU32(data, nodePos); nodePos += 4
                let messageQueueLen = try readU16(data, nodePos); nodePos += 2
                let reductions = try readU32(data, nodePos); nodePos += 4
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                nodeEntries.append(Wire.ObservatoryNode(pid: pid, parentPid: parentPid, name: name, processClass: processClass, depth: depth, memory: memory, messageQueueLen: messageQueueLen, reductions: reductions, sparkline: []))
            }

        case 0x03:
            var sparkPos = sectionStart
            while sparkPos < sectionEnd {
                guard sparkPos + 2 <= sectionEnd else { throw ProtocolDecodeError.malformed }
                let pidLen = Int(data[sparkPos]); sparkPos += 1
                guard sparkPos + pidLen + 1 <= sectionEnd else { throw ProtocolDecodeError.malformed }
                let pid = try decodeUTF8(data[sparkPos..<(sparkPos + pidLen)]) ?? ""
                sparkPos += pidLen
                let sampleCount = Int(data[sparkPos]); sparkPos += 1
                guard sparkPos + sampleCount * 2 <= sectionEnd else { throw ProtocolDecodeError.malformed }
                var samples: [Float] = []
                try FrameDecodeAccounting.reserve(.arrayEntries, sampleCount)
                samples.reserveCapacity(sampleCount)
                for _ in 0..<sampleCount {
                    let raw = try readU16(data, sparkPos)
                    try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                    samples.append(Float(raw) / 65535.0)
                    sparkPos += 2
                }
                sparklinesByPid[pid] = samples
            }

        default:
            break
        }

        pos = sectionEnd
    }

    try FrameDecodeAccounting.reserve(.arrayEntries, nodeEntries.count)
    let nodes = nodeEntries.map { node in
        Wire.ObservatoryNode(pid: node.pid, parentPid: node.parentPid, name: node.name, processClass: node.processClass, depth: node.depth, memory: node.memory, messageQueueLen: node.messageQueueLen, reductions: node.reductions, sparkline: sparklinesByPid[node.pid] ?? [])
    }
    guard nodeCount == nodes.count else { throw ProtocolDecodeError.malformed }

    return (.guiObservatory(visible: visible, nodeCount: nodeCount, nodes: nodes), 5 + payloadLen)
}

func decodeGUIFileTreeSelectionCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU16(data, rest))
    let payloadStart = rest + 2
    guard data.count >= payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    guard payloadLen >= 7 else { throw ProtocolDecodeError.malformed }
    let flags = data[payloadStart]
    var pos = payloadStart + 1
    let generation = try readU32(data, pos); pos += 4
    let selectedIdLen = Int(try readU16(data, pos)); pos += 2
    guard pos + selectedIdLen == payloadStart + payloadLen else { throw ProtocolDecodeError.malformed }
    let selectedId = try decodeUTF8(data[pos..<(pos + selectedIdLen)]) ?? ""
    return (.guiFileTreeSelection(generation: generation, selectedId: selectedId, focused: flags & 0x01 != 0), 3 + payloadLen)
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

func decodeGUIStatusBarCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // Sectioned wire format: opcode(1) + section_count(1) + sections...
    // Each section: section_id(1) + section_len(2) + payload(section_len)
    // Unknown sections are skipped (forward compatibility).
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let sectionCount = Int(data[rest])
    var pos = rest + 1

    // Defaults for all fields (sections may be absent or in any order)
    var contentKind: UInt8 = 0
    var mode: UInt8 = 0
    var flags: UInt8 = 0
    var cursorLine: UInt32 = 0
    var cursorCol: UInt32 = 0
    var lineCount: UInt32 = 0
    var errorCount: UInt16 = 0
    var warningCount: UInt16 = 0
    var infoCount: UInt16 = 0
    var hintCount: UInt16 = 0
    var backgroundSubagentCount: UInt16 = 0
    var backgroundSubagentLabel = ""
    var lspStatus: UInt8 = 0
    var parserStatus: UInt8 = 0
    var gitBranch = ""
    var gitAdded: UInt16 = 0
    var gitModified: UInt16 = 0
    var gitDeleted: UInt16 = 0
    var icon = ""
    var iconColorR: UInt8 = 0
    var iconColorG: UInt8 = 0
    var iconColorB: UInt8 = 0
    var filename = ""
    var filetype = ""
    var message = ""
    var messageActions: [Wire.EmptyListAction] = []
    var needsYouCount = 0
    var macroRecording: UInt8 = 0
    var modelName = ""
    var messageCount: UInt32 = 0
    var sessionStatus: UInt8 = 0
    var agentStatus: UInt8 = 0
    var activeToolName = ""
    var agentSectionRange: Range<Int>? = nil
    var indent = StatusBarUpdate.IndentInfo(kind: 0, size: 2)
    var modelineSegmentsPresent = false
    var modelineLeftSegments: [Wire.StatusBarSegment] = []
    var modelineRightSegments: [Wire.StatusBarSegment] = []
    var modelineInspectionKey = ""
    var selection = StatusBarUpdate.SelectionInfo(mode: 0, size: 0)
    var pendingKeys = ""
    var review: StatusBarUpdate.Review? = nil
    var conflictIndex: UInt32?
    var conflictKeys: (keepMine: String, useAgent: String)?

    for _ in 0..<sectionCount {
        let section = try readSection16(data, at: pos, containingEnd: data.endIndex)
        let sectionId = section.id
        let sectionLen = section.end - section.start
        let sStart = section.start

        switch sectionId {
        case 0x01: // Identity: content_kind(1) + mode(1) + flags(1)
            guard sectionLen >= 3 else { break }
            contentKind = data[sStart]
            mode = data[sStart + 1]
            flags = data[sStart + 2]

        case 0x02: // Cursor: cursor_line(4) + cursor_col(4) + line_count(4)
            guard sectionLen >= 12 else { break }
            cursorLine = try readU32(data, sStart)
            cursorCol = try readU32(data, sStart + 4)
            lineCount = try readU32(data, sStart + 8)

        case 0x03: // Diagnostic counts: error(2) + warning(2) + info(2) + hint(2)
            guard sectionLen == 8 else { throw ProtocolDecodeError.malformed }
            errorCount = try readU16(data, sStart)
            warningCount = try readU16(data, sStart + 2)
            infoCount = try readU16(data, sStart + 4)
            hintCount = try readU16(data, sStart + 6)

        case 0x04: // Language: lsp_status(1) + parser_status(1)
            guard sectionLen >= 2 else { break }
            lspStatus = data[sStart]
            parserStatus = data[sStart + 1]

        case 0x05: // Git: branch_len(1) + branch + added(2) + modified(2) + deleted(2)
            guard sectionLen >= 1 else { break }
            let brLen = Int(data[sStart])
            guard sectionLen >= 1 + brLen + 6 else { break }
            gitBranch = try decodeUTF8(data[(sStart + 1)..<(sStart + 1 + brLen)]) ?? ""
            gitAdded = try readU16(data, sStart + 1 + brLen)
            gitModified = try readU16(data, sStart + 3 + brLen)
            gitDeleted = try readU16(data, sStart + 5 + brLen)

        case 0x06: // File: icon_len(1) + icon + r(1) + g(1) + b(1) + filename_len(2) + filename + filetype_len(1) + filetype
            guard sectionLen >= 1 else { break }
            let iLen = Int(data[sStart])
            guard sectionLen >= 1 + iLen + 3 + 2 else { break }
            icon = try decodeUTF8(data[(sStart + 1)..<(sStart + 1 + iLen)]) ?? ""
            iconColorR = data[sStart + 1 + iLen]
            iconColorG = data[sStart + 2 + iLen]
            iconColorB = data[sStart + 3 + iLen]
            let fnLen = Int(try readU16(data, sStart + 4 + iLen))
            guard sectionLen >= 6 + iLen + fnLen + 1 else { break }
            filename = try decodeUTF8(data[(sStart + 6 + iLen)..<(sStart + 6 + iLen + fnLen)]) ?? ""
            let ftLen = Int(data[sStart + 6 + iLen + fnLen])
            guard sectionLen >= 7 + iLen + fnLen + ftLen else { break }
            filetype = try decodeUTF8(data[(sStart + 7 + iLen + fnLen)..<(sStart + 7 + iLen + fnLen + ftLen)]) ?? ""

        case 0x07: // Message: msg_len(2) + msg
            guard sectionLen >= 2 else { break }
            let mLen = Int(try readU16(data, sStart))
            if sectionLen >= 2 + mLen, mLen > 0 {
                message = try decodeUTF8(data[(sStart + 2)..<(sStart + 2 + mLen)]) ?? ""
            }

        case 0x13: // MessageActions: the next steps the notice names
            let (actions, _) = try GeneratedProtocol.decodeGuiStatusBarMessageActions(data, sStart, sStart + sectionLen)
            messageActions = actions.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) }

        case 0x14: // NeedsYou: how many tasks need you (u16), present only while some do
            guard sectionLen >= 2 else { throw ProtocolDecodeError.malformed }
            needsYouCount = Int(try readU16(data, sStart))

        case 0x08: // Recording: macro_recording(1)
            guard sectionLen >= 1 else { break }
            macroRecording = data[sStart]

        case 0x09: // Agent: varies by content_kind
            agentSectionRange = sStart..<(sStart + sectionLen)

        case 0x0A: // Indent: indent_type(1) + indent_size(1)
            guard sectionLen >= 2 else { break }
            indent = StatusBarUpdate.IndentInfo(kind: data[sStart], size: data[sStart + 1])

        case 0x0B: // ModelineSegments: format(1) + left_count(2) + right_count(2) + segments...
            guard sectionLen >= 5 else { throw ProtocolDecodeError.malformed }
            let version = data[sStart]
            guard version == 4 else { break }
            modelineSegmentsPresent = true
            let leftCount = Int(try readU16(data, sStart + 1))
            let rightCount = Int(try readU16(data, sStart + 3))
            var segmentPos = sStart + 5
            let sectionEnd = sStart + sectionLen
            modelineLeftSegments = try decodeStatusBarSegments(data: data, pos: &segmentPos, count: leftCount, end: sectionEnd, version: version)
            modelineRightSegments = try decodeStatusBarSegments(data: data, pos: &segmentPos, count: rightCount, end: sectionEnd, version: version)
            if let control = modelineRightSegments.last, control.kind == "modeline_inspection", control.text.isEmpty, control.command == "inspect_modeline" {
                modelineInspectionKey = control.key
                modelineRightSegments.removeLast()
            }
            guard segmentPos == sectionEnd else { throw ProtocolDecodeError.malformed }

        case 0x0C: // Selection: selection_mode(1) + selection_size(4)
            guard sectionLen >= 5 else { break }
            selection = StatusBarUpdate.SelectionInfo(mode: data[sStart], size: try readU32(data, sStart + 1))

        case 0x0E: // PendingKeys (showcmd): keys_len(2) + keys
            guard sectionLen >= 2 else { break }
            let pkLen = Int(try readU16(data, sStart))
            if sectionLen >= 2 + pkLen, pkLen > 0 {
                pendingKeys = try decodeUTF8(data[(sStart + 2)..<(sStart + 2 + pkLen)]) ?? ""
            }

        case 0x10: // Review: path:string16, freshness:u8, generation:u32, item_id:string16
            var reviewPos = sStart
            let path = try readString16(data: data, pos: &reviewPos, end: section.end)
            guard reviewPos + 5 <= section.end,
                  let freshness = StatusBarUpdate.Review.Freshness(rawValue: data[reviewPos])
            else { throw ProtocolDecodeError.malformed }
            reviewPos += 1
            let generation = try readU32(data, reviewPos)
            reviewPos += 4
            let itemID = try readString16(data: data, pos: &reviewPos, end: section.end)
            guard reviewPos == section.end else { throw ProtocolDecodeError.malformed }
            review = .init(path: path, freshness: freshness, generation: generation, itemID: itemID)

        case 0x11: // One-based index of the exact selected fork conflict.
            guard sectionLen == 4, conflictIndex == nil else { throw ProtocolDecodeError.malformed }
            let index = try readU32(data, sStart)
            guard index > 0 else { throw ProtocolDecodeError.malformed }
            conflictIndex = index

        case 0x12: // BEAM-authored key hints: keep_mine_key:string16, use_agent_key:string16.
            var keysPos = sStart
            let keepMine = try readString16(data: data, pos: &keysPos, end: section.end)
            let useAgent = try readString16(data: data, pos: &keysPos, end: section.end)
            guard keysPos == section.end else { throw ProtocolDecodeError.malformed }
            conflictKeys = (keepMine, useAgent)

        default:
            break // Skip unknown sections (forward compatibility)
        }

        pos = sStart + sectionLen
    }

    if let conflictIndex {
        guard let offer = review, offer.generation != 0, !offer.itemID.isEmpty
        else { throw ProtocolDecodeError.malformed }
        review = .init(path: offer.path, freshness: offer.freshness, generation: offer.generation, itemID: offer.itemID, conflictIndex: conflictIndex, keepMineKey: conflictKeys?.keepMine ?? "", useAgentKey: conflictKeys?.useAgent ?? "")
    }

    if let agentSectionRange {
        let sStart = agentSectionRange.lowerBound
        let sectionLen = agentSectionRange.count
        let sectionEnd = sStart + sectionLen

        if contentKind == 0 {
            guard sectionLen >= 1 else { throw ProtocolDecodeError.malformed }
            guard sectionLen >= 5 else { throw ProtocolDecodeError.malformed }
            var pos = sStart
            agentStatus = data[pos]
            pos += 1
            backgroundSubagentCount = try readU16(data, pos)
            pos += 2
            let labelLen = Int(try readU16(data, pos))
            pos += 2
            guard sectionLen >= (pos - sStart) + labelLen else { throw ProtocolDecodeError.malformed }
            backgroundSubagentLabel = try decodeUTF8(data[pos..<(pos + labelLen)]) ?? ""
            pos += labelLen
            if pos < sectionEnd {
                let toolLen = Int(data[pos])
                pos += 1
                guard sectionLen >= (pos - sStart) + toolLen else { throw ProtocolDecodeError.malformed }
                activeToolName = try decodeUTF8(data[pos..<(pos + toolLen)]) ?? ""
            }
        } else {
            guard sectionLen >= 1 else { throw ProtocolDecodeError.malformed }
            var pos = sStart
            let mnLen = Int(data[pos])
            guard sectionLen >= 11 + mnLen else { throw ProtocolDecodeError.malformed }
            pos += 1
            modelName = try decodeUTF8(data[pos..<(pos + mnLen)]) ?? ""
            pos += mnLen
            messageCount = try readU32(data, pos)
            pos += 4
            sessionStatus = data[pos]
            pos += 1
            agentStatus = data[pos]
            pos += 1
            backgroundSubagentCount = try readU16(data, pos)
            pos += 2
            let labelLen = Int(try readU16(data, pos))
            pos += 2
            guard sectionLen >= (pos - sStart) + labelLen else { throw ProtocolDecodeError.malformed }
            backgroundSubagentLabel = try decodeUTF8(data[pos..<(pos + labelLen)]) ?? ""
            pos += labelLen
            if pos < sectionEnd {
                let toolLen = Int(data[pos])
                pos += 1
                guard sectionLen >= (pos - sStart) + toolLen else { throw ProtocolDecodeError.malformed }
                activeToolName = try decodeUTF8(data[pos..<(pos + toolLen)]) ?? ""
            }
        }
    }

    let update = StatusBarUpdate(
        contentKind: contentKind, mode: mode,
        cursorLine: cursorLine, cursorCol: cursorCol, lineCount: lineCount,
        flags: flags,
        lspStatus: lspStatus, gitBranch: gitBranch,
        message: message, filetype: filetype,
        errorCount: errorCount, warningCount: warningCount,
        modelName: modelName, messageCount: messageCount, sessionStatus: sessionStatus,
        infoCount: infoCount, hintCount: hintCount, macroRecording: macroRecording,
        parserStatus: parserStatus, agentStatus: agentStatus,
        activeToolName: activeToolName,
        gitAdded: gitAdded, gitModified: gitModified, gitDeleted: gitDeleted,
        icon: icon, iconColorR: iconColorR, iconColorG: iconColorG, iconColorB: iconColorB,
        filename: filename,
        backgroundSubagentCount: backgroundSubagentCount,
        backgroundSubagentLabel: backgroundSubagentLabel,
        indent: indent,
        modelineSegmentsPresent: modelineSegmentsPresent,
        modelineLeftSegments: modelineLeftSegments,
        modelineRightSegments: modelineRightSegments,
        modelineInspectionKey: modelineInspectionKey,
        selection: selection,
        pendingKeys: pendingKeys,
        review: review,
        messageActions: messageActions,
        needsYouCount: needsYouCount
    )
    return (.guiStatusBar(update), pos - offset)
}

func decodeGUIGitStatusCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // Header: repo_state:1, syncing:1, ahead:2, behind:2, branch_len:2, branch, entry_count:2
    //
    // gui_git_status stays hand-written (ticket #2225 ruling): this decoder is
    // strict where the generated one is lenient. It range-validates repo_state
    // (<= 2), syncing (0/1), entry section (<= 3) and status (<= 7) and rejects
    // invalid UTF-8 via readRequiredUTF8, throwing .malformed. The generated
    // GuiGitStatusFields decoder maps unknown enum bytes to a default and
    // coalesces invalid UTF-8 to "", so swapping it would silently accept
    // payloads this path rejects. Strict IS the byte-neutral outcome here, so
    // it is intentionally not migrated.
    guard data.count >= rest + 10 else { throw ProtocolDecodeError.malformed }
    let gsRepoState = data[rest]
    guard gsRepoState <= 2 else { throw ProtocolDecodeError.malformed }
    let gsSyncingByte = data[rest + 1]
    guard gsSyncingByte == 0 || gsSyncingByte == 1 else { throw ProtocolDecodeError.malformed }
    let gsSyncing = gsSyncingByte == 1
    let gsAhead = try readU16(data, rest + 2)
    let gsBehind = try readU16(data, rest + 4)
    let gsBranchLen = Int(try readU16(data, rest + 6))
    guard data.count >= rest + 8 + gsBranchLen + 2 else { throw ProtocolDecodeError.malformed }
    let gsBranchData = data[(rest + 8)..<(rest + 8 + gsBranchLen)]
    let gsBranchName = try readRequiredUTF8(gsBranchData)
    let gsEntryCount = Int(try readU16(data, rest + 8 + gsBranchLen))
    var gsEntries: [Wire.GitStatusEntry] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, gsEntryCount)
    gsEntries.reserveCapacity(gsEntryCount)
    var gsPos = rest + 10 + gsBranchLen
    for _ in 0..<gsEntryCount {
        // path_hash:4, section:1, status:1, path_len:2, path
        guard data.count >= gsPos + 8 else { throw ProtocolDecodeError.malformed }
        let gsPathHash = try readU32(data, gsPos)
        let gsSection = data[gsPos + 4]
        guard gsSection <= 3 else { throw ProtocolDecodeError.malformed }
        let gsStatus = data[gsPos + 5]
        guard gsStatus <= 7 else { throw ProtocolDecodeError.malformed }
        let gsPathLen = Int(try readU16(data, gsPos + 6))
        guard data.count >= gsPos + 8 + gsPathLen else { throw ProtocolDecodeError.malformed }
        let gsPathData = data[(gsPos + 8)..<(gsPos + 8 + gsPathLen)]
        let gsPath = try readRequiredUTF8(gsPathData)
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        gsEntries.append(Wire.GitStatusEntry(pathHash: gsPathHash, section: gsSection, status: gsStatus, path: gsPath))
        gsPos += 8 + gsPathLen
    }
    // Toast section: toast_present:1, [toast_level:1, action:1, msg_len:2, msg, id:8]
    var gsToast: (message: String, level: UInt8, action: UInt8)? = nil
    var gsToastID: UInt64 = 0
    guard data.count >= gsPos + 1 else { throw ProtocolDecodeError.malformed }
    let gsToastPresent = data[gsPos]
    gsPos += 1
    guard gsToastPresent == 0 || gsToastPresent == 1 else { throw ProtocolDecodeError.malformed }
    if gsToastPresent == 1 {
        guard data.count >= gsPos + 4 else { throw ProtocolDecodeError.malformed }
        let gsToastLevel = data[gsPos]
        let gsToastAction = data[gsPos + 1]
        let gsToastMsgLen = Int(try readU16(data, gsPos + 2))
        gsPos += 4
        guard data.count >= gsPos + gsToastMsgLen else { throw ProtocolDecodeError.malformed }
        let gsToastMsgData = data[gsPos..<(gsPos + gsToastMsgLen)]
        let gsToastMsg = try readRequiredUTF8(gsToastMsgData)
        gsPos += gsToastMsgLen
        gsToastID = try readU64(data, gsPos)
        gsPos += 8
        gsToast = (message: gsToastMsg, level: gsToastLevel, action: gsToastAction)
    }

    guard data.count >= gsPos + 2 else { throw ProtocolDecodeError.malformed }
    let gsEntryBasePathLen = Int(try readU16(data, gsPos))
    gsPos += 2
    guard data.count >= gsPos + gsEntryBasePathLen + 2 else { throw ProtocolDecodeError.malformed }
    let gsEntryBasePathData = data[gsPos..<(gsPos + gsEntryBasePathLen)]
    let gsEntryBasePath = try readRequiredUTF8(gsEntryBasePathData)
    gsPos += gsEntryBasePathLen

    let gsLastCommitMessageLen = Int(try readU16(data, gsPos))
    gsPos += 2
    guard data.count >= gsPos + gsLastCommitMessageLen else { throw ProtocolDecodeError.malformed }
    let gsLastCommitMessageData = data[gsPos..<(gsPos + gsLastCommitMessageLen)]
    let gsLastCommitMessage = try readRequiredUTF8(gsLastCommitMessageData)
    gsPos += gsLastCommitMessageLen
    // Terminal cursor (u32) and collapsed section mask (u8) do not affect native presentation.
    guard data.count >= gsPos + 23 else { throw ProtocolDecodeError.malformed }
    let gsStashCount = try readU16(data, gsPos)
    let gsPanelID = try readU64(data, gsPos + 7)
    let gsCommitTargetID = try readU64(data, gsPos + 15)
    guard (gsPanelID == 0) == (gsCommitTargetID == 0) else { throw ProtocolDecodeError.malformed }
    gsPos += 23
    // The trailing empty_list describes a clean tree; an empty title means the tree is not clean.
    guard let (gsEmptyList, gsEmptyEnd) = try? GeneratedProtocol.decodeEmptyList(data, gsPos, data.count) else {
        throw ProtocolDecodeError.malformed
    }
    gsPos = gsEmptyEnd
    let gsEmpty: Wire.EmptyList? = gsEmptyList.title.isEmpty ? nil : Wire.EmptyList(
        glyph: gsEmptyList.glyph, title: gsEmptyList.title, why: gsEmptyList.why, selected: gsEmptyList.selected,
        actions: gsEmptyList.actions.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) }
    )
    return (.guiGitStatus(repoState: gsRepoState, syncing: gsSyncing, ahead: gsAhead, behind: gsBehind, branchName: gsBranchName, entries: gsEntries, toast: gsToast, entryBasePath: gsEntryBasePath, lastCommitMessage: gsLastCommitMessage, stashCount: gsStashCount, toastID: gsToastID, panelID: gsPanelID, commitTargetID: gsCommitTargetID, empty: gsEmpty),
            gsPos - offset)
}

func decodeGUITaskReviewCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU32(data, rest))
    let start = rest + 4
    guard data.count >= start + payloadLength else { throw ProtocolDecodeError.malformed }
    let (fields, end) = try GeneratedProtocol.decodeGuiTaskReviewFields(data, start, start + payloadLength)
    guard end == start + payloadLength, fields.replaceNodes <= 1,
          fields.generation == 0
            ? fields.windowID == 0 && fields.offer == 0 && fields.selectedLine == UInt32.max && fields.closedGroups.isEmpty && fields.nodes.isEmpty
            : fields.windowID != 0 else { throw ProtocolDecodeError.malformed }
    let nodes = try fields.nodes.map { node in
        guard let kind = Wire.TaskReview.Kind(rawValue: node.kind.rawValue) else { throw ProtocolDecodeError.malformed }
        let rowFields = try node.fields.map { field in
            guard let role = Wire.TaskReview.Role(rawValue: field.role.rawValue),
                  field.action <= 4, field.firstByte <= field.lastByte else { throw ProtocolDecodeError.malformed }
            return Wire.TaskReview.Field(role: role, state: field.state, action: field.action,
                                         firstByte: field.firstByte, lastByte: field.lastByte, text: field.text)
        }
        return Wire.TaskReview.Node(id: node.id, parentID: node.parentID, kind: kind,
                                    line: node.line, flags: node.flags, fields: rowFields)
    }
    return (.guiTaskReview(.init(windowID: fields.windowID, generation: fields.generation,
                                 offer: fields.offer, selectedLine: fields.selectedLine == UInt32.max ? nil : fields.selectedLine,
                                 closedGroups: Set(fields.closedGroups.map(\.line)),
                                 replaceNodes: fields.replaceNodes == 1, nodes: nodes)), 5 + payloadLength)
}

func decodeGUITasksDrawerCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU32(data, rest))
    let start = rest + 4
    guard data.count >= start + payloadLength else { throw ProtocolDecodeError.malformed }
    let (fields, _) = try GeneratedProtocol.decodeGuiTasksDrawerFields(data, start, start + payloadLength)
    try FrameDecodeAccounting.reserve(.arrayEntries, fields.rows.count)
    let hint = { (hint: GeneratedProtocol.TasksDrawerHint) in Wire.TasksDrawer.Hint(key: hint.key, label: hint.label) }
    let drawer = Wire.TasksDrawer(
        visible: fields.visible != 0, focused: fields.focused != 0,
        name: fields.name, title: fields.title, note: fields.note,
        counts: fields.counts.compactMap { count in
            SpineState(wire: count.state).map { (state: $0, count: Int(count.count)) }
        },
        hints: fields.hints.map(hint),
        rows: fields.rows.map { row in
            Wire.TasksDrawer.Row(
                id: row.id, depth: row.depth, isLastChild: row.flags & 0x01 != 0,
                isSelected: row.flags & 0x02 != 0, state: SpineState(wire: row.state),
                title: row.title, words: row.words, age: row.age,
                detail: row.detail.map(\.text), actions: row.actions.map(hint),
                approvalOffer: row.approvalOffer
            )
        },
        view: Wire.TasksDrawer.View(rawValue: fields.view) ?? .list,
        viewTitle: fields.viewTitle, viewLines: fields.viewLines.map(\.text),
        viewLineNumbers: fields.viewLines.map(\.number),
        viewOffset: Int(fields.viewOffset), prompt: fields.prompt,
        empty: fields.hasEmpty == 0 ? nil : Wire.EmptyList(
            glyph: fields.empty.glyph, title: fields.empty.title, why: fields.empty.why,
            selected: fields.empty.selected,
            actions: fields.empty.actions.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) }
        ),
        keyOffer: fields.keyOffer
    )
    return (.guiTasksDrawer(drawer), 5 + payloadLength)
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

func decodeGUISidebarsCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU32(data, rest))
    let payloadStart = rest + 4
    let payloadEnd = payloadStart + payloadLen
    guard data.count >= payloadEnd, payloadLen >= 5 else { throw ProtocolDecodeError.malformed }

    var pos = payloadStart
    let version = data[pos]; pos += 1
    let count = Int(try readU16(data, pos)); pos += 2
    let activeId = try readString16(data: data, pos: &pos, end: payloadEnd)
    var sidebars: [Wire.SidebarMetadata] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    sidebars.reserveCapacity(count)

    for _ in 0..<count {
        let id = try readString16(data: data, pos: &pos, end: payloadEnd)
        let displayName = try readString16(data: data, pos: &pos, end: payloadEnd)
        let semanticKind = try readString16(data: data, pos: &pos, end: payloadEnd)
        let icon = try readString16(data: data, pos: &pos, end: payloadEnd)
        guard pos + 7 <= payloadEnd else { throw ProtocolDecodeError.malformed }
        let order = try readU16(data, pos); pos += 2
        let flags = data[pos]; pos += 1
        let preferredWidth = try readU16(data, pos); pos += 2
        let rawBadgeCount = try readU16(data, pos); pos += 2
        let badgeCount: UInt16? = rawBadgeCount == UInt16.max ? nil : rawBadgeCount

        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        sidebars.append(Wire.SidebarMetadata(
            id: id,
            displayName: displayName,
            semanticKind: semanticKind,
            icon: icon,
            order: order,
            visible: flags & 0x01 != 0,
            focused: flags & 0x02 != 0,
            preferredWidth: preferredWidth,
            badgeCount: badgeCount
        ))
    }

    guard pos == payloadEnd else { throw ProtocolDecodeError.malformed }
    return (.guiSidebars(version: version, activeId: activeId, sidebars: sidebars), 5 + payloadLen)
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

private func legacyFileTreeState(treeFlags: UInt8) -> UInt8 {
    if treeFlags & 0x01 == 0 { return 0 }
    if treeFlags & 0x10 != 0 { return 2 }
    return 3
}

/// Decodes format 4 modeline segments: name, colours, attrs, text and target, then drop rank, flags (bit 0: has a compact form), state, compact text, key and label, then the icon name and detail text.
private func decodeStatusBarSegments(data: Data, pos: inout Int, count: Int, end: Int, version: UInt8) throws -> [Wire.StatusBarSegment] {
    var segments: [Wire.StatusBarSegment] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    segments.reserveCapacity(count)

    for index in 0..<count {
        guard pos + 1 <= end else { throw ProtocolDecodeError.malformed }
        let kindLen = Int(data[pos]); pos += 1
        guard pos + kindLen <= end else { throw ProtocolDecodeError.malformed }
        guard let kind = try decodeUTF8(data[pos..<(pos + kindLen)]) else { throw ProtocolDecodeError.malformed }
        pos += kindLen

        guard pos + 9 <= end else { throw ProtocolDecodeError.malformed }
        let fg = try readU24(data, pos); pos += 3
        let bg = try readU24(data, pos); pos += 3
        let attrs = data[pos]; pos += 1
        let textLen = Int(try readU16(data, pos)); pos += 2
        guard pos + textLen + 2 <= end else { throw ProtocolDecodeError.malformed }
        guard let text = try decodeUTF8(data[pos..<(pos + textLen)]) else { throw ProtocolDecodeError.malformed }
        pos += textLen
        let commandLen = Int(try readU16(data, pos)); pos += 2
        guard pos + commandLen <= end else { throw ProtocolDecodeError.malformed }
        guard let command = try decodeUTF8(data[pos..<(pos + commandLen)]) else { throw ProtocolDecodeError.malformed }
        pos += commandLen
        guard pos + 5 <= end else { throw ProtocolDecodeError.malformed }
        let drop = data[pos]
        let hasCompact = data[pos + 1] & 0x01 != 0
        let state = SpineState(wire: data[pos + 2])
        pos += 3
        let compactLen = Int(try readU16(data, pos)); pos += 2
        guard pos + compactLen + 1 <= end else { throw ProtocolDecodeError.malformed }
        guard let compact = try decodeUTF8(data[pos..<(pos + compactLen)]) else { throw ProtocolDecodeError.malformed }
        pos += compactLen
        let keyLen = Int(data[pos]); pos += 1
        guard pos + keyLen + 2 <= end else { throw ProtocolDecodeError.malformed }
        guard let key = try decodeUTF8(data[pos..<(pos + keyLen)]) else { throw ProtocolDecodeError.malformed }
        pos += keyLen
        let labelLen = Int(try readU16(data, pos)); pos += 2
        guard pos + labelLen + 1 <= end else { throw ProtocolDecodeError.malformed }
        guard let label = try decodeUTF8(data[pos..<(pos + labelLen)]) else { throw ProtocolDecodeError.malformed }
        pos += labelLen
        let iconLen = Int(data[pos]); pos += 1
        guard pos + iconLen + 2 <= end else { throw ProtocolDecodeError.malformed }
        guard let icon = try decodeUTF8(data[pos..<(pos + iconLen)]) else { throw ProtocolDecodeError.malformed }
        pos += iconLen
        let detailLen = Int(try readU16(data, pos)); pos += 2
        guard pos + detailLen <= end else { throw ProtocolDecodeError.malformed }
        guard let detail = try decodeUTF8(data[pos..<(pos + detailLen)]) else { throw ProtocolDecodeError.malformed }
        pos += detailLen
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        segments.append(Wire.StatusBarSegment(id: index, kind: kind, text: text, fgColor: fg, bgColor: bg, attrs: attrs, command: command, drop: drop, compact: hasCompact ? compact : nil, state: state, key: key, label: label, icon: icon, detail: detail))
    }

    return segments
}
