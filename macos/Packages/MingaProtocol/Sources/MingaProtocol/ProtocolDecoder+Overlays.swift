import Foundation

func decodeGUICompletionCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // Schema-generated decoder (gui_completion command_fields). The generated
    // GuiCompletionFields mirrors the Go decoder's field order and conditional
    // tail; we map it into the existing RenderCommand shape. CompletionKind's
    // raw value matches the UInt8 kind the hand-written decoder produced.
    do {
        let (fields, nextPos) = try GeneratedProtocol.decodeGuiCompletionFields(data, rest, data.count)
        try FrameDecodeAccounting.reserve(.arrayEntries, fields.items.count)
        let items = fields.items.map {
            Wire.CompletionItem(
                kind: $0.kind.rawValue,
                label: $0.label,
                detail: $0.detail,
                id: $0.id,
                source: $0.source,
                matchRanges: $0.matchRanges.map { Wire.CompletionMatchRange(start: $0.start, length: $0.length) }
            )
        }
        return (.guiCompletion(
            visible: fields.visible != 0,
            anchorRow: fields.cursorRow,
            anchorCol: fields.cursorCol,
            selectedIndex: fields.selectedOffset,
            selectedItemID: fields.selectedItemID,
            items: items,
            documentation: [],
            totalCount: fields.totalCount,
            matchedCount: fields.matchedCount,
            incomplete: fields.incomplete != 0,
            generation: fields.generation
        ), nextPos - offset)
    } catch let error as FrameResourceError {
        throw error
    } catch {
        throw ProtocolDecodeError.malformed
    }
}

func decodeGUICompletionSelectionCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU16(data, rest))
    let payloadStart = rest + 2
    let payloadEnd = payloadStart + payloadLen
    guard payloadEnd <= data.count, payloadLen >= 7 else { throw ProtocolDecodeError.malformed }
    var pos = payloadStart
    let generation = try readU32(data, pos); pos += 4
    let selectedItemID = try readString8(data: data, pos: &pos, end: payloadEnd)
    guard pos + 2 <= payloadEnd else { throw ProtocolDecodeError.malformed }
    let documentationLen = Int(try readU16(data, pos)); pos += 2
    guard pos + documentationLen == payloadEnd else { throw ProtocolDecodeError.malformed }
    // An empty field means the item has no documentation.
    var documentation: [Wire.HoverLine] = []
    if documentationLen > 0 {
        guard documentationLen >= 2 else { throw ProtocolDecodeError.malformed }
        let lineCount = Int(try readU16(data, pos)); pos += 2
        documentation = try decodeRichLines(data, &pos, count: lineCount)
    }
    guard pos == payloadEnd else { throw ProtocolDecodeError.malformed }
    return (.guiCompletionSelection(generation: generation, selectedItemID: selectedItemID, documentation: documentation), 3 + payloadLen)
}

func decodeGUIWhichKeyCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // Hand framing with schema-generated element decoders (docs/GUI_PROTOCOL.md, gui_which_key).
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    if data[rest] == 0 { return (.guiWhichKey(.hidden), 2) }
    do {
        let end = data.count
        var pos = rest + 1
        let (path, pathEnd) = try GeneratedProtocol.decodeString16Window(data, pos, end)
        pos = pathEnd
        guard pos < end else { throw ProtocolDecodeError.malformed }
        let crumbCount = Int(data[pos])
        pos += 1
        try FrameDecodeAccounting.reserve(.arrayEntries, crumbCount)
        var breadcrumb: [Wire.WhichKeyCrumb] = []
        for _ in 0..<crumbCount {
            let (crumb, next) = try GeneratedProtocol.decodeWhichKeyCrumb(data, pos, end)
            breadcrumb.append(Wire.WhichKeyCrumb(key: crumb.key, label: crumb.label, path: crumb.path))
            pos = next
        }
        let (count, countEnd) = try GeneratedProtocol.decodeString16Window(data, pos, end)
        pos = countEnd
        guard pos + 1 < end else { throw ProtocolDecodeError.malformed }
        let countTone = Wire.WhichKeyCountTone(byte: data[pos])
        pos += 1
        let hintCount = Int(data[pos])
        pos += 1
        try FrameDecodeAccounting.reserve(.arrayEntries, hintCount)
        var hints: [Wire.WhichKeyHint] = []
        for _ in 0..<hintCount {
            let (hint, next) = try GeneratedProtocol.decodeWhichKeyHint(data, pos, end)
            hints.append(Wire.WhichKeyHint(key: hint.key, label: hint.label))
            pos = next
        }
        guard pos + 2 <= end else { throw ProtocolDecodeError.malformed }
        let entryCount = Int(try readU16(data, pos))
        pos += 2
        try FrameDecodeAccounting.reserve(.arrayEntries, entryCount)
        var entries: [Wire.WhichKeyEntry] = []
        entries.reserveCapacity(entryCount)
        for _ in 0..<entryCount {
            let (e, next) = try GeneratedProtocol.decodeWhichKeyEntry(data, pos, end)
            entries.append(Wire.WhichKeyEntry(kind: e.kind, key: e.key, codepoint: e.codepoint, modifiers: e.modifiers,
                                              label: e.label, section: e.section, count: e.count,
                                              countTone: Wire.WhichKeyCountTone(byte: e.countTone), platformKey: e.platformKey,
                                              icon: ""))
            pos = next
        }
        let model = Wire.WhichKey(visible: true, path: path, breadcrumb: breadcrumb, count: count, countTone: countTone,
                                  hints: hints, entries: entries)
        return (.guiWhichKey(model), pos - offset)
    } catch let error as FrameResourceError {
        throw error
    } catch {
        throw ProtocolDecodeError.malformed
    }
}

func decodeGUIPickerCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // Sectioned format: opcode(1) + section_count(1) + sections...
    // Hidden picker: opcode(1) + 0(1) (zero sections, visible defaults to false)
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let pickerSectionCount = Int(data[rest])
    if pickerSectionCount == 0 {
        return (.guiPicker(visible: false, selectedIndex: 0, filteredCount: 0, totalCount: 0, title: "", query: "", hasPreview: false, items: [], modePrefix: "", loadStatus: .ready, queryGeneration: 0, acknowledgedQueryEditSeq: 0, activationGeneration: 0), 2)
    }
    var pickerPos = rest + 1
    var pkVisible = false
    var pkSelectedIndex: UInt16 = 0
    var pkFilteredCount: UInt16 = 0
    var pkTotalCount: UInt16 = 0
    var pkHasPreview = false
    var pkTitle = ""
    var pkQuery = ""
    var pkItems: [Wire.PickerItem] = []
    var pkModePrefix = ""
    var pkLoadStatus: Wire.PickerLoadStatus = .ready
    var pkQueryGeneration: UInt32 = 0
    var pkAcknowledgedQueryEditSeq: UInt32 = 0
    var pkKeys: [Wire.PickerKey] = []
    var pkListRevision: UInt32 = 0
    var pkEnterSelects = false
    var pkActivationGeneration: UInt32 = 0
    var pkEmpty: Wire.EmptyList? = nil
    var pkListKeys = false
    var pkHints: [Wire.KeyHint] = []
    var pkPresentation: Wire.PickerPresentation = .popup

    // The section-dispatch loop stays hand-written (it owns the outer framing);
    // each section body is decoded by the schema-generated, window-aware
    // decoder. `psEnd = psStart + psLen` is the section window: every generated
    // read stays inside it. Absent tail fields take their zero value. A
    // truncated section throws, which the caller maps
    // to .malformed exactly as before.
    for _ in 0..<pickerSectionCount {
        guard data.count - pickerPos >= 5 else { throw ProtocolDecodeError.malformed }
        let psId = data[pickerPos]
        let psLen = Int(try readU32(data, pickerPos + 1))
        let psStart = pickerPos + 5
        guard data.count >= psStart + psLen else { throw ProtocolDecodeError.malformed }
        let psEnd = psStart + psLen

        do {
            switch psId {
            case 0x01: // Header
                let (h, _) = try GeneratedProtocol.decodeGuiPickerHeader(data, psStart, psEnd)
                pkVisible = h.visible != 0
                pkSelectedIndex = h.selectedIndex
                pkFilteredCount = h.filteredCount
                pkTotalCount = h.totalCount
                pkHasPreview = h.hasPreview != 0
                pkTitle = h.title
                pkActivationGeneration = h.activationGeneration
                pkListRevision = h.listRevision
                pkPresentation = Wire.PickerPresentation(rawValue: h.presentation) ?? .popup

            case 0x02: // Query
                let (q, _) = try GeneratedProtocol.decodeGuiPickerQuery(data, psStart, psEnd)
                pkQuery = q.text
                pkQueryGeneration = q.generation
                pkAcknowledgedQueryEditSeq = q.acknowledgedEditSeq

            case 0x05: // Mode prefix
                let (m, _) = try GeneratedProtocol.decodeGuiPickerModePrefix(data, psStart, psEnd)
                pkModePrefix = m.text

            case 0x03: // Items
                let (items, _) = try GeneratedProtocol.decodeGuiPickerItems(data, psStart, psEnd)
                try FrameDecodeAccounting.reserve(.arrayEntries, items.count)
                pkItems = items.map {
                    Wire.PickerItem(
                        iconColor: $0.iconColor, flags: $0.flags, label: $0.label,
                        description: $0.description, annotation: $0.annotation,
                        matchPositions: $0.matchPositions,
                        activationID: $0.activationID,
                        status: $0.status,
                        statusTone: Wire.PickerStatusTone(rawValue: $0.statusTone.rawValue) ?? .absent,
                        group: $0.group,
                        subgroup: $0.subgroup
                    )
                }

            case 0x06: // LoadStatus
                let (s, _) = try GeneratedProtocol.decodeGuiPickerLoadStatus(data, psStart, psEnd)
                switch s.status {
                case 1: pkLoadStatus = .loading
                // The encoder always writes a (valid-UTF-8) message for status 2,
                // so the generated decoder reproduces it exactly; the old
                // `?? "Unknown error"` fallback only covered invalid UTF-8, which
                // the wire never carries.
                case 2: pkLoadStatus = .error(s.message)
                default: pkLoadStatus = .ready
                }

            case 0x07: // Empty state: the picker offers next steps instead of results
                let (e, _) = try GeneratedProtocol.decodeGuiPickerEmpty(data, psStart, psEnd)
                pkEmpty = Wire.EmptyList(
                    glyph: e.empty.glyph, title: e.empty.title, why: e.empty.why, selected: e.empty.selected,
                    actions: e.empty.actions.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) }
                )
                pkListKeys = e.listKeys != 0
                pkHints = e.hints.map { Wire.KeyHint(keys: $0.keys, word: $0.word) }
            case 0x08: // Keys
                let (keys, end) = try GeneratedProtocol.decodeGuiPickerKeys(data, psStart, psEnd)
                guard end == psEnd else { throw ProtocolDecodeError.malformed }
                try FrameDecodeAccounting.reserve(.arrayEntries, keys.count)
                pkKeys = keys.map { key in
                    let delta: Int = switch key.preview {
                    case .next: 1
                    case .previous: -1
                    case .none, .completion: 0
                    }
                    return Wire.PickerKey(codepoint: key.codepoint, modifiers: key.modifiers, delta: delta, completesQuery: key.preview == .completion)
                }
            case 0x09: // Preview activation with unmodified Enter
                let (permission, _) = try GeneratedProtocol.decodeGuiPickerEnterSelection(data, psStart, psEnd)
                pkEnterSelects = permission.selects == 1
            case 0x0A: // Hints for a populated switcher
                let (hints, _) = try GeneratedProtocol.decodeGuiPickerHints(data, psStart, psEnd)
                pkHints = hints.map { Wire.KeyHint(keys: $0.keys, word: $0.word) }

            default: break
            }
        } catch let error as FrameResourceError {
            throw error
        } catch {
            throw ProtocolDecodeError.malformed
        }

        pickerPos = psEnd
    }

    return (.guiPicker(visible: pkVisible, selectedIndex: pkSelectedIndex, filteredCount: pkFilteredCount, totalCount: pkTotalCount, title: pkTitle, query: pkQuery, hasPreview: pkHasPreview, items: pkItems, modePrefix: pkModePrefix, loadStatus: pkLoadStatus, queryGeneration: pkQueryGeneration, acknowledgedQueryEditSeq: pkAcknowledgedQueryEditSeq, activationGeneration: pkActivationGeneration, listRevision: pkListRevision, empty: pkEmpty, listKeys: pkListKeys, keys: pkKeys, enterSelects: pkEnterSelects, hints: pkHints, presentation: pkPresentation), pickerPos - offset)
}

func decodeGUIPickerSelectionCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU16(data, rest))
    let payloadStart = rest + 2
    guard payloadLen == 12, payloadStart + payloadLen <= data.count else { throw ProtocolDecodeError.malformed }
    let generation = try readU32(data, payloadStart)
    let selectedItemID = try readU32(data, payloadStart + 4)
    // The final u32 was the picker-only action selection and is reserved.
    return (.guiPickerSelection(generation: generation, selectedItemID: selectedItemID), 3 + payloadLen)
}

func decodeGUIPickerPreviewCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let visible = data[rest] != 0
    if !visible {
        return (.guiPickerPreview(visible: false, lines: []), 2)
    }
    guard data.count >= rest + 3 else { throw ProtocolDecodeError.malformed }
    let lineCount = Int(try readU16(data, rest + 1))
    var lines: [Wire.PickerPreviewLine] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, lineCount)
    lines.reserveCapacity(lineCount)
    var pos2 = rest + 3
    for _ in 0..<lineCount {
        guard data.count >= pos2 + 1 else { throw ProtocolDecodeError.malformed }
        let segCount = Int(data[pos2])
        pos2 += 1
        var segments: Wire.PickerPreviewLine = []
        try FrameDecodeAccounting.reserve(.arrayEntries, segCount)
        segments.reserveCapacity(segCount)
        for _ in 0..<segCount {
            guard data.count >= pos2 + 6 else { throw ProtocolDecodeError.malformed }
            let fgColor = try readU24(data, pos2)
            let segFlags = data[pos2 + 3]
            let textLen = Int(try readU16(data, pos2 + 4))
            guard data.count >= pos2 + 6 + textLen else { throw ProtocolDecodeError.malformed }
            let text = try decodeUTF8(data[(pos2 + 6)..<(pos2 + 6 + textLen)]) ?? ""
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            segments.append(Wire.PickerPreviewSegment(fgColor: UInt32(fgColor), bold: segFlags & 0x01 != 0, text: text))
            pos2 += 6 + textLen
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        lines.append(segments)
    }
    return (.guiPickerPreview(visible: true, lines: lines), pos2 - offset)
}

func decodeGUIMinibufferCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // visible(1)
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let mbVisible = data[rest] != 0
    guard mbVisible else {
        return (.guiMinibuffer(visible: false, mode: .command, cursorPos: 0xFFFF, prompt: "",
                                input: "", context: "", selectedIndex: 0, totalCandidates: 0, candidates: [], generation: 0), 2)
    }
    // mode(1) + cursor_pos(2) + prompt_len(1)
    guard data.count >= rest + 5 else { throw ProtocolDecodeError.malformed }
    let mbMode = data[rest + 1]
    let mbCursorPos = try readU16(data, rest + 2)
    let mbPromptLen = Int(data[rest + 4])
    var mbPos = rest + 5
    // prompt
    guard data.count >= mbPos + mbPromptLen else { throw ProtocolDecodeError.malformed }
    let mbPrompt = try decodeUTF8(data[mbPos..<(mbPos + mbPromptLen)]) ?? ""
    mbPos += mbPromptLen
    // input_len(2) + input
    guard data.count >= mbPos + 2 else { throw ProtocolDecodeError.malformed }
    let mbInputLen = Int(try readU16(data, mbPos)); mbPos += 2
    guard data.count >= mbPos + mbInputLen else { throw ProtocolDecodeError.malformed }
    let mbInput = try decodeUTF8(data[mbPos..<(mbPos + mbInputLen)]) ?? ""
    mbPos += mbInputLen
    // context_len(2) + context
    guard data.count >= mbPos + 2 else { throw ProtocolDecodeError.malformed }
    let mbContextLen = Int(try readU16(data, mbPos)); mbPos += 2
    guard data.count >= mbPos + mbContextLen else { throw ProtocolDecodeError.malformed }
    let mbContext = try decodeUTF8(data[mbPos..<(mbPos + mbContextLen)]) ?? ""
    mbPos += mbContextLen
    // selected_index(2) + candidate_count(2) + total_candidates(2)
    guard data.count >= mbPos + 6 else { throw ProtocolDecodeError.malformed }
    let mbSelIndex = try readU16(data, mbPos); mbPos += 2
    let mbCandCount = Int(try readU16(data, mbPos)); mbPos += 2
    let mbTotalCandidates = try readU16(data, mbPos); mbPos += 2
    // candidates
    var mbCandidates: [Wire.MinibufferCandidate] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, mbCandCount)
    mbCandidates.reserveCapacity(mbCandCount)
    for _ in 0..<mbCandCount {
        // match_score(1) + label_len(2)
        guard data.count >= mbPos + 3 else { break }
        let score = data[mbPos]; mbPos += 1
        let candLabelLen = Int(try readU16(data, mbPos)); mbPos += 2
        guard data.count >= mbPos + candLabelLen else { break }
        let candLabel = try decodeUTF8(data[mbPos..<(mbPos + candLabelLen)]) ?? ""
        mbPos += candLabelLen
        // desc_len(2) + desc
        guard data.count >= mbPos + 2 else { break }
        let candDescLen = Int(try readU16(data, mbPos)); mbPos += 2
        guard data.count >= mbPos + candDescLen else { break }
        let candDesc = try decodeUTF8(data[mbPos..<(mbPos + candDescLen)]) ?? ""
        mbPos += candDescLen
        // annotation_len(2) + annotation
        guard data.count >= mbPos + 2 else { break }
        let candAnnotLen = Int(try readU16(data, mbPos)); mbPos += 2
        guard data.count >= mbPos + candAnnotLen else { break }
        let candAnnot = try decodeUTF8(data[mbPos..<(mbPos + candAnnotLen)]) ?? ""
        mbPos += candAnnotLen
        // match_pos_count(1) + match_positions(count * 2)
        guard data.count >= mbPos + 1 else { break }
        let matchPosCount = Int(data[mbPos]); mbPos += 1
        var matchPositions: [UInt16] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, matchPosCount)
        matchPositions.reserveCapacity(matchPosCount)
        for _ in 0..<matchPosCount {
            guard data.count >= mbPos + 2 else { break }
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            matchPositions.append(try readU16(data, mbPos)); mbPos += 2
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        mbCandidates.append(Wire.MinibufferCandidate(id: "", matchScore: score, label: candLabel, description: candDesc, annotation: candAnnot, matchPositions: matchPositions))
    }
    guard mbCandidates.count == mbCandCount, data.count >= mbPos + 4 else {
        throw ProtocolDecodeError.malformed
    }
    let mbGeneration = try readU32(data, mbPos)
    mbPos += 4
    for index in mbCandidates.indices {
        guard data.count >= mbPos + 2 else { throw ProtocolDecodeError.malformed }
        let idLength = Int(try readU16(data, mbPos))
        mbPos += 2
        guard data.count >= mbPos + idLength else { throw ProtocolDecodeError.malformed }
        mbCandidates[index].id = try decodeUTF8(data[mbPos..<(mbPos + idLength)]) ?? ""
        mbPos += idLength
    }
    return (.guiMinibuffer(visible: true, mode: MinibufferMode(rawValue: mbMode), cursorPos: mbCursorPos,
                            prompt: mbPrompt, input: mbInput, context: mbContext,
                            selectedIndex: mbSelIndex, totalCandidates: mbTotalCandidates,
                            candidates: mbCandidates, generation: mbGeneration), mbPos - offset)
}

func decodeGUIHoverPopupCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // visible(1)
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let hVisible = data[rest] != 0
    guard hVisible else {
        return (.guiHoverPopup(visible: false, anchorRow: 0, anchorCol: 0,
                                focused: false, scrollOffset: 0, lines: []), 2)
    }
    // anchor_row(2) + anchor_col(2) + focused(1) + scroll_offset(2) + line_count(2)
    guard data.count >= rest + 10 else { throw ProtocolDecodeError.malformed }
    let hAnchorRow = try readU16(data, rest + 1)
    let hAnchorCol = try readU16(data, rest + 3)
    let hFocused = data[rest + 5] != 0
    let hScrollOffset = try readU16(data, rest + 6)
    let hLineCount = Int(try readU16(data, rest + 8))
    var hPos = rest + 10
    let hLines = try decodeRichLines(data, &hPos, count: hLineCount)
    return (.guiHoverPopup(visible: true, anchorRow: hAnchorRow, anchorCol: hAnchorCol,
                            focused: hFocused, scrollOffset: hScrollOffset, lines: hLines),
            hPos - offset)
}

func decodeGUIHoverActionCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count >= rest + 3 else { throw ProtocolDecodeError.malformed }
    let payloadLen = Int(try readU16(data, rest))
    guard payloadLen > 0, data.count >= rest + 2 + payloadLen else { throw ProtocolDecodeError.malformed }
    let payloadStart = rest + 2
    let size = 3 + payloadLen
    if data[payloadStart] == 0 {
        guard payloadLen == 1 else { throw ProtocolDecodeError.malformed }
        return (.guiHoverAction(.hidden), size)
    }
    // valid(1) + offer_id(8) + flags(1) + open_label(string16) + open_key(string16) + actions_key(string16)
    guard data[payloadStart] == 1, payloadLen >= 16 else { throw ProtocolDecodeError.malformed }
    let offer = try readU64(data, payloadStart + 1)
    let flags = data[payloadStart + 9]
    let labelLength = Int(try readU16(data, payloadStart + 10))
    guard offer != 0, flags <= 0x1f, payloadLen >= 16 + labelLength else { throw ProtocolDecodeError.malformed }
    let labelStart = payloadStart + 12
    let label = try decodeUTF8(data[labelStart..<(labelStart + labelLength)]) ?? ""
    let keyLengthStart = labelStart + labelLength
    let keyLength = Int(try readU16(data, keyLengthStart))
    guard payloadLen >= 16 + labelLength + keyLength else { throw ProtocolDecodeError.malformed }
    let keyStart = keyLengthStart + 2
    let key = try decodeUTF8(data[keyStart..<(keyStart + keyLength)]) ?? ""
    let actionsKeyLengthStart = keyStart + keyLength
    let actionsKeyLength = Int(try readU16(data, actionsKeyLengthStart))
    guard payloadLen == 16 + labelLength + keyLength + actionsKeyLength else { throw ProtocolDecodeError.malformed }
    let actionsKeyStart = actionsKeyLengthStart + 2
    let actionsKey = try decodeUTF8(data[actionsKeyStart..<(actionsKeyStart + actionsKeyLength)]) ?? ""
    return (.guiHoverAction(.init(
        id: offer, showsActions: flags & 0x01 != 0, canFocusDocument: flags & 0x02 != 0,
        canCopyDocument: flags & 0x04 != 0, canCloseDocument: flags & 0x08 != 0,
        hasDocumentLinks: flags & 0x10 != 0,
        openLabel: label, openKey: key, actionsKey: actionsKey
    )), size)
}

func decodeGUISignatureHelpCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // visible(1)
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let shVisible = data[rest] != 0
    guard shVisible else {
        return (.guiSignatureHelp(visible: false, anchorRow: 0, anchorCol: 0,
                                  activeSignature: 0, activeParameter: 0, signatures: []), 2)
    }
    // anchor_row(2) + anchor_col(2) + active_signature(1) + active_parameter(1) + signature_count(1)
    guard data.count >= rest + 8 else { throw ProtocolDecodeError.malformed }
    let shAnchorRow = try readU16(data, rest + 1)
    let shAnchorCol = try readU16(data, rest + 3)
    let shActiveSig = data[rest + 5]
    let shActiveParam = data[rest + 6]
    let shSigCount = Int(data[rest + 7])
    var shPos = rest + 8
    var signatures: [Wire.Signature] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, shSigCount)
    signatures.reserveCapacity(shSigCount)
    for _ in 0..<shSigCount {
        // label_len(2) + label
        guard data.count >= shPos + 2 else { break }
        let labelLen = Int(try readU16(data, shPos)); shPos += 2
        guard data.count >= shPos + labelLen else { break }
        let label = try decodeUTF8(data[shPos..<(shPos + labelLen)]) ?? ""
        shPos += labelLen
        // doc_len(2) + doc
        guard data.count >= shPos + 2 else { break }
        let docLen = Int(try readU16(data, shPos)); shPos += 2
        guard data.count >= shPos + docLen else { break }
        let doc = try decodeUTF8(data[shPos..<(shPos + docLen)]) ?? ""
        shPos += docLen
        // param_count(1)
        guard data.count >= shPos + 1 else { break }
        let paramCount = Int(data[shPos]); shPos += 1
        var params: [Wire.SignatureParameter] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, paramCount)
        params.reserveCapacity(paramCount)
        for _ in 0..<paramCount {
            // label_len(2) + label + doc_len(2) + doc
            guard data.count >= shPos + 2 else { break }
            let pLabelLen = Int(try readU16(data, shPos)); shPos += 2
            guard data.count >= shPos + pLabelLen else { break }
            let pLabel = try decodeUTF8(data[shPos..<(shPos + pLabelLen)]) ?? ""
            shPos += pLabelLen
            guard data.count >= shPos + 2 else { break }
            let pDocLen = Int(try readU16(data, shPos)); shPos += 2
            guard data.count >= shPos + pDocLen else { break }
            let pDoc = try decodeUTF8(data[shPos..<(shPos + pDocLen)]) ?? ""
            shPos += pDocLen
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            params.append(Wire.SignatureParameter(label: pLabel, documentation: pDoc))
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        signatures.append(Wire.Signature(label: label, documentation: doc, parameters: params))
    }
    return (.guiSignatureHelp(visible: true, anchorRow: shAnchorRow, anchorCol: shAnchorCol,
                               activeSignature: shActiveSig, activeParameter: shActiveParam,
                               signatures: signatures), shPos - offset)
}

func decodeGUIFloatPopupCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // visible(1)
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let fpVisible = data[rest] != 0
    guard fpVisible else {
        return (.guiFloatPopup(visible: false, width: 0, height: 0, title: "", lines: []), 2)
    }
    // width(2) + height(2) + title_len(2)
    guard data.count >= rest + 7 else { throw ProtocolDecodeError.malformed }
    let fpWidth = try readU16(data, rest + 1)
    let fpHeight = try readU16(data, rest + 3)
    let fpTitleLen = Int(try readU16(data, rest + 5))
    var fpPos = rest + 7
    guard data.count >= fpPos + fpTitleLen else { throw ProtocolDecodeError.malformed }
    let fpTitle = try decodeUTF8(data[fpPos..<(fpPos + fpTitleLen)]) ?? ""
    fpPos += fpTitleLen
    // line_count(2)
    guard data.count >= fpPos + 2 else { throw ProtocolDecodeError.malformed }
    let fpLineCount = Int(try readU16(data, fpPos)); fpPos += 2
    var fpLines: [String] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, fpLineCount)
    fpLines.reserveCapacity(fpLineCount)
    for _ in 0..<fpLineCount {
        guard data.count >= fpPos + 2 else { throw ProtocolDecodeError.malformed }
        let lineLen = Int(try readU16(data, fpPos)); fpPos += 2
        guard data.count >= fpPos + lineLen else { throw ProtocolDecodeError.malformed }
        let line = try decodeUTF8(data[fpPos..<(fpPos + lineLen)]) ?? ""
        fpPos += lineLen
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        fpLines.append(line)
    }
    return (.guiFloatPopup(visible: true, width: fpWidth, height: fpHeight,
                            title: fpTitle, lines: fpLines), fpPos - offset)
}

func decodeGUIActMenuCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    var header = try ByteCursor(data, range: rest..<data.endIndex)
    let payloadLength = Int(try header.readUInt32())
    let payload = try header.readSubcursor(count: payloadLength)
    let end = payload.offset + payloadLength
    do {
        let (fields, decodedEnd) = try GeneratedProtocol.decodeGuiActMenuFields(data, payload.offset, end)
        guard decodedEnd == end, fields.visible <= 1 else { throw ProtocolDecodeError.malformed }
        if fields.visible == 0 { return (.guiActMenu(nil), 5 + payloadLength) }
        guard let role = Wire.ActMenu.Role(rawValue: fields.role), fields.offerID != 0,
              fields.lead.count <= 2, fields.boundKeys <= 1,
              (fields.anchorRow < UInt16.max - 1 && fields.anchorColumn < UInt16.max - 1) ||
                fields.anchorRow == fields.anchorColumn else {
            throw ProtocolDecodeError.malformed
        }
        func row(_ fields: GeneratedProtocol.ActMenuRow) -> Wire.ActMenu.Row {
            .init(id: fields.id, key: fields.key, label: fields.label, hint: fields.hint,
                  detail: fields.detail, section: fields.section, destructive: fields.destructive != 0)
        }
        return (.guiActMenu(.init(
            offerID: fields.offerID, role: role, anchorRow: fields.anchorRow, anchorColumn: fields.anchorColumn,
            selectedID: fields.selected, title: fields.title, query: fields.query,
            lead: fields.lead.map(row), rows: fields.rows.map(row), boundKeys: fields.boundKeys != 0
        )), 5 + payloadLength)
    } catch is GeneratedProtocol.DecodeError {
        throw ProtocolDecodeError.malformed
    }
}

func decodeGUIWhichKeyPanelCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    var header = try ByteCursor(data, range: rest..<data.endIndex)
    let payloadLength = Int(try header.readUInt32())
    let payload = try header.readSubcursor(count: payloadLength)
    let end = payload.offset + payloadLength
    do {
        let (fields, decodedEnd) = try GeneratedProtocol.decodeGuiWhichKeyPanelFields(data, payload.offset, end)
        guard decodedEnd == end, fields.visible <= 1 else { throw ProtocolDecodeError.malformed }
        if fields.visible == 0 {
            return (.guiWhichKey(Wire.WhichKey(visible: false, path: "", breadcrumb: [], count: "", countTone: .muted, hints: [], entries: [])), 5 + payloadLength)
        }
        let breadcrumb = fields.crumbs.map { Wire.WhichKeyCrumb(key: $0.key, label: $0.label, path: $0.path) }
        let hints = fields.hints.map { Wire.WhichKeyHint(key: $0.key, label: $0.label) }
        let entries = fields.entries.map {
            Wire.WhichKeyEntry(kind: $0.kind, key: $0.key, codepoint: $0.codepoint, modifiers: $0.modifiers,
                               label: $0.label, section: $0.section, count: $0.count,
                               countTone: Wire.WhichKeyCountTone(byte: $0.countTone), platformKey: $0.platformKey,
                               icon: $0.icon)
        }
        let model = Wire.WhichKey(visible: true, path: fields.path, breadcrumb: breadcrumb, count: fields.count,
                                  countTone: Wire.WhichKeyCountTone(byte: fields.countTone), hints: hints, entries: entries)
        return (.guiWhichKey(model), 5 + payloadLength)
    } catch is GeneratedProtocol.DecodeError {
        throw ProtocolDecodeError.malformed
    }
}

func decodeGUISearchStateCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    // Protocol v21: opcode(1) + payload_len(2) + active(1) + match_count(4) + current_index(4) + flags(1) + query(string16) + session_id(4) + acknowledged_edit_seq(4) + status(1)
    guard data.count >= rest + 2 else { throw ProtocolDecodeError.malformed }
    let ssPayloadLen = Int(try readU16(data, rest))
    guard data.count >= rest + 2 + ssPayloadLen, ssPayloadLen >= 21 else {
        throw ProtocolDecodeError.malformed
    }
    let ssStart = rest + 2
    let ssEnd = ssStart + ssPayloadLen
    let ssActive = data[ssStart] != 0
    let ssMatchCount = try readU32(data, ssStart + 1)
    let ssCurrentIndex = try readU32(data, ssStart + 5)
    let ssFlags = data[ssStart + 9]
    var ssPos = ssStart + 10
    let ssQuery = try readString16(data: data, pos: &ssPos, end: ssEnd)
    guard ssPos + 9 == ssEnd else { throw ProtocolDecodeError.malformed }
    let ssSessionID = try readU32(data, ssPos)
    let ssAcknowledgedEditSeq = try readU32(data, ssPos + 4)
    let ssStatus = data[ssPos + 8]
    guard ssStatus <= maximumSearchStatus else { throw ProtocolDecodeError.malformed }
    return (.guiSearchState(active: ssActive, matchCount: ssMatchCount, currentIndex: ssCurrentIndex, flags: ssFlags, query: ssQuery, sessionID: ssSessionID, acknowledgedEditSeq: ssAcknowledgedEditSeq, status: ssStatus), 1 + 2 + ssPayloadLen)
}

/// Reads `count` styled documentation lines, the layout hover and completion documentation share.
func decodeRichLines(_ data: Data, _ hPos: inout Int, count hLineCount: Int) throws -> [Wire.HoverLine] {
    var hLines: [Wire.HoverLine] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, hLineCount)
    hLines.reserveCapacity(hLineCount)
    for _ in 0..<hLineCount {
        // line_type(1) + segment_count(2)
        guard data.count >= hPos + 3 else { throw ProtocolDecodeError.malformed }
        let lineType = Wire.HoverLineType(rawValue: data[hPos]) ?? .text
        let segCount = Int(try readU16(data, hPos + 1))
        hPos += 3
        var segments: [Wire.HoverSegment] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, segCount)
        segments.reserveCapacity(segCount)
        for _ in 0..<segCount {
            // standard: style(1) + text_len(2) + text
            // syntaxHighlighted: style(1=13) + fg_rgb(3) + flags(1) + text_len(2) + text
            // link: style(1=14/15) + action_id(2) + text_len(2) + text
            guard data.count >= hPos + 1 else { throw ProtocolDecodeError.malformed }
            let style = Wire.HoverStyle(rawValue: data[hPos]) ?? .plain
            hPos += 1
            var linkID: UInt16?
            if style == .link || style == .selectedLink {
                let id = try readU16(data, hPos)
                guard id >= 2 else { throw ProtocolDecodeError.malformed }
                linkID = id
                hPos += 2
            }
            let fgColor: UInt32?
            let flags: UInt8
            let textLen: Int
            if style == .syntaxHighlighted {
                guard data.count >= hPos + 6 else { throw ProtocolDecodeError.malformed }
                fgColor = UInt32(try readU24(data, hPos))
                flags = data[hPos + 3]
                textLen = Int(try readU16(data, hPos + 4))
                hPos += 6
            } else {
                guard data.count >= hPos + 2 else { throw ProtocolDecodeError.malformed }
                fgColor = nil
                flags = 0
                textLen = Int(try readU16(data, hPos))
                hPos += 2
            }
            guard data.count >= hPos + textLen else { throw ProtocolDecodeError.malformed }
            let text = try decodeUTF8(data[hPos..<(hPos + textLen)]) ?? ""
            hPos += textLen
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            segments.append(Wire.HoverSegment(style: style, fgColor: fgColor, flags: flags, text: text, linkID: linkID))
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        hLines.append(Wire.HoverLine(lineType: lineType, segments: segments))
    }
    return hLines
}
