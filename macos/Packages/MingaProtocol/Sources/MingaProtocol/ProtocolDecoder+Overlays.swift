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

// The shared Rust core decodes and retains which-key, the picker with its preview, and the minibuffer; Swift reads them from its chrome snapshot. These walk their bespoke framing only far enough to step over them, so the core alone decides what they hold and refuses what it cannot read.

/// The size of a `gui_which_key` command.
func coreOwnedWhichKeyCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() != 0 else { return 2 }
    try skipString16(&cursor) // path
    for _ in 0..<(try cursor.readUInt8()) { // crumbs: key, label, path
        try skipString8(&cursor)
        try skipString16(&cursor)
        try skipString16(&cursor)
    }
    try skipString16(&cursor) // count
    try cursor.advance(by: 1) // count tone
    for _ in 0..<(try cursor.readUInt8()) { // hints: key, label
        try skipString8(&cursor)
        try skipString16(&cursor)
    }
    for _ in 0..<(try cursor.readUInt16()) { // entries
        try cursor.advance(by: 1) // kind
        try skipString8(&cursor) // key
        try cursor.advance(by: 5) // codepoint, modifiers
        try skipString16(&cursor) // label
        try skipString16(&cursor) // section
        try skipString16(&cursor) // count
        try cursor.advance(by: 1) // count tone
        try skipString8(&cursor) // platform key
    }
    return cursor.index - rest + 1
}

/// The size of a `gui_picker_preview` command.
func coreOwnedPickerPreviewCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() != 0 else { return 2 }
    for _ in 0..<(try cursor.readUInt16()) {
        for _ in 0..<(try cursor.readUInt8()) {
            try cursor.advance(by: 4) // fg, flags
            try skipString16(&cursor)
        }
    }
    return cursor.index - rest + 1
}

/// The size of a `gui_minibuffer` command.
func coreOwnedMinibufferCommandSize(data: Data, rest: Int) throws -> Int {
    var cursor = try ByteCursor(data, range: rest..<data.endIndex)
    guard try cursor.readUInt8() != 0 else { return 2 }
    try cursor.advance(by: 3) // mode, cursor position
    try skipString8(&cursor) // prompt
    try skipString16(&cursor) // input
    try skipString16(&cursor) // context
    try cursor.advance(by: 2) // selected index
    let candidateCount = Int(try cursor.readUInt16())
    try cursor.advance(by: 2) // total candidates
    for _ in 0..<candidateCount {
        try cursor.advance(by: 1) // match score
        try skipString16(&cursor) // label
        try skipString16(&cursor) // description
        try skipString16(&cursor) // annotation
        try cursor.advance(by: 2 * Int(try cursor.readUInt8())) // match positions
    }
    try cursor.advance(by: 4) // generation
    for _ in 0..<candidateCount { try skipString16(&cursor) } // candidate ids
    return cursor.index - rest + 1
}

private func skipString8(_ cursor: inout ByteCursor) throws {
    try cursor.advance(by: Int(try cursor.readUInt8()))
}

private func skipString16(_ cursor: inout ByteCursor) throws {
    try cursor.advance(by: Int(try cursor.readUInt16()))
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
