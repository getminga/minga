import Foundation

// The extension surfaces Swift still decodes until the shared Rust core holds them (#5824).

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
