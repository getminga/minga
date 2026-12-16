import Foundation

private func turnPresentation(_ detail: GeneratedProtocol.AgentTranscriptEntryDetails) throws -> Wire.AgentTurnPresentation? {
    let footer: Wire.AgentReplyFooter?
    switch detail.footerKind {
    case 0 where detail.footerLabel.isEmpty && detail.footerDuration.isEmpty:
        footer = nil
    case 1 where !detail.footerLabel.isEmpty && detail.footerDuration.isEmpty:
        footer = .waiting(label: detail.footerLabel)
    case 2 where !detail.footerLabel.isEmpty && !detail.footerDuration.isEmpty:
        footer = .changed(label: detail.footerLabel, duration: detail.footerDuration)
    default:
        throw ProtocolDecodeError.malformed
    }
    let timestamp = detail.timestamp.isEmpty ? nil : detail.timestamp
    guard timestamp != nil || footer != nil else { return nil }
    return .init(timestamp: timestamp, footer: footer)
}

func decodeGUISubagentPeekCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    let count = Int(try readU32(data, rest))
    let start = rest + 4
    let end = start + count
    guard end <= data.endIndex else { throw ProtocolDecodeError.malformed }
    let (peek, next) = try GeneratedProtocol.decodeGuiSubagentPeekFields(data, start, end)
    guard next == end, peek.panes.count <= 1 else { throw ProtocolDecodeError.malformed }
    let steps = peek.steps.map {
        Wire.SubagentPeek.Step(entryID: $0.entryID, token: $0.token, label: $0.label, report: $0.report)
    }
    var pane: Wire.SubagentPeek.Pane?
    if let fields = peek.panes.first {
        let index = Int(fields.index)
        guard peek.parentWindowID != 0, fields.windowID != 0, !fields.token.isEmpty,
              index > 0, index <= fields.siblings.count, fields.siblings[index - 1].token == fields.token else {
            throw ProtocolDecodeError.malformed
        }
        func rect(_ r: GeneratedProtocol.Rect) -> Wire.SubagentPeek.Rect {
            .init(row: r.row, col: r.col, width: r.width, height: r.height)
        }
        pane = .init(
            windowID: fields.windowID, parentRect: rect(fields.parentRect), peekRect: rect(fields.peekRect),
            token: fields.token, parent: fields.parent, title: fields.title, state: fields.state, elapsed: fields.elapsed,
            index: fields.index, siblings: fields.siblings.map { .init(token: $0.token, title: $0.title, state: $0.state) },
            brief: fields.brief, result: fields.result, prompt: fields.prompt,
            cursorRow: fields.cursorRow, cursorColumn: fields.cursorColumn, flags: fields.flags, notice: fields.notice
        )
    }
    return (.guiSubagentPeek(.init(parentWindowID: peek.parentWindowID, steps: steps, pane: pane)), 5 + count)
}

func decodeGUIAgentTranscriptDetails(data: Data, rest: Int) throws -> (GeneratedProtocol.GuiAgentTranscriptDetailsFields, Int) {
    let length = Int(try readU32(data, rest))
    let start = rest + 4
    let end = start + length
    guard end <= data.endIndex else { throw ProtocolDecodeError.malformed }
    let (details, next) = try GeneratedProtocol.decodeGuiAgentTranscriptDetailsFields(data, start, end)
    guard next == end, !details.entries.isEmpty else { throw ProtocolDecodeError.malformed }
    return (details, 5 + length)
}

func decodeGUIAgentTranscriptCommand(data: Data, rest: Int, isSubagentPeek: Bool, details: GeneratedProtocol.GuiAgentTranscriptDetailsFields? = nil) throws -> (RenderCommand?, Int) {
    // len32 framing: opcode(1) + payload_len(4) + payload (GUI_PROTOCOL.md 0x86).
    //   header: version(1)=1 + mode(1) + epoch(4) + truncated(1)
    //   full_replace (mode 0): count(4)
    //   append (mode 1): trim_front(4) + base_count(4) + count(4)
    //   both: count * [ id(4), body_len(4), body ]. Body uses the shared agent-chat message body codec.
    guard data.count >= rest + 4 else { throw ProtocolDecodeError.malformed }
    let transcriptPayloadLen = Int(try readU32(data, rest))
    let transcriptPayloadStart = rest + 4
    let transcriptEnd = transcriptPayloadStart + transcriptPayloadLen
    guard data.count >= transcriptEnd else { throw ProtocolDecodeError.malformed }
    // Minimum: 7-byte header + full_replace count(4).
    guard transcriptPayloadLen >= 11 else { throw ProtocolDecodeError.malformed }

    let transcriptVersion = data[transcriptPayloadStart]
    guard transcriptVersion == 1 else { throw ProtocolDecodeError.malformed }
    let transcriptMode = data[transcriptPayloadStart + 1]
    // Only full_replace (0) and append (1) exist. Rejecting anything else here is
    // load-bearing: the layout branch below is mode==1-shaped while the consumer's
    // apply branch is mode==0-shaped, so an unknown mode passed through would be
    // parsed with one layout and applied with the other (split-brain).
    guard transcriptMode <= 1 else { throw ProtocolDecodeError.malformed }
    let transcriptEpoch = try readU32(data, transcriptPayloadStart + 2)
    let transcriptTruncated = data[transcriptPayloadStart + 6] != 0
    if let details, details.epoch != transcriptEpoch { throw ProtocolDecodeError.malformed }

    let transcriptTrimFront: UInt32
    let transcriptBaseCount: UInt32
    let transcriptCount: Int
    var transcriptPos: Int
    if transcriptMode == 1 {
        // append: trim_front(4) + base_count(4) + count(4) after the 7-byte header.
        guard transcriptPayloadLen >= 19 else { throw ProtocolDecodeError.malformed }
        transcriptTrimFront = try readU32(data, transcriptPayloadStart + 7)
        transcriptBaseCount = try readU32(data, transcriptPayloadStart + 11)
        transcriptCount = Int(try readU32(data, transcriptPayloadStart + 15))
        transcriptPos = transcriptPayloadStart + 19
    } else {
        // full_replace: count(4) after the 7-byte header.
        transcriptTrimFront = 0
        transcriptBaseCount = 0
        transcriptCount = Int(try readU32(data, transcriptPayloadStart + 7))
        transcriptPos = transcriptPayloadStart + 11
    }

    // A corrupt count must fail as .malformed, not as a giant allocation: each entry
    // needs at least its 8-byte id+body_len header, so count is bounded by the payload.
    guard transcriptCount <= (transcriptEnd - transcriptPos) / 8 else {
        throw ProtocolDecodeError.malformed
    }
    var transcriptMessages: [Wire.ChatMessage] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, transcriptCount)
    transcriptMessages.reserveCapacity(transcriptCount)
    let entries = details?.entries ?? []
    var detailIndex = 0
    for _ in 0..<transcriptCount {
        guard transcriptPos + 8 <= transcriptEnd else { throw ProtocolDecodeError.malformed }
        let entryId = try readU32(data, transcriptPos)
        let bodyLen = Int(try readU32(data, transcriptPos + 4))
        let bodyStart = transcriptPos + 8
        let bodyEnd = bodyStart + bodyLen
        guard bodyEnd <= transcriptEnd else { throw ProtocolDecodeError.malformed }

        let detail: GeneratedProtocol.AgentTranscriptEntryDetails?
        if detailIndex < entries.count, entries[detailIndex].id == entryId {
            detail = entries[detailIndex]
            detailIndex += 1
        } else {
            detail = nil
        }
        let candidates = try decodeChatMessageBodyCandidates(data: data, beamId: entryId, bodyStart: bodyStart, end: bodyEnd, detail: detail)
        guard let candidate = candidates.first(where: { $0.nextOffset == bodyEnd }) else {
            throw ProtocolDecodeError.malformed
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        let message = candidate.message
        if let detail, let presentation = try turnPresentation(detail) {
            transcriptMessages.append(.init(
                beamId: message.beamId, content: message.content, retainedOutputOffer: message.retainedOutputOffer,
                sourceOffer: message.sourceOffer, presentation: presentation
            ))
        } else {
            transcriptMessages.append(message)
        }
        transcriptPos = bodyEnd
    }

    guard transcriptPos == transcriptEnd, detailIndex == entries.count else { throw ProtocolDecodeError.malformed }
    if isSubagentPeek {
        return (.guiSubagentPeekTranscript(mode: transcriptMode, epoch: transcriptEpoch, truncated: transcriptTruncated, trimFront: transcriptTrimFront, baseCount: transcriptBaseCount, messages: transcriptMessages), 5 + transcriptPayloadLen)
    }
    return (.guiAgentTranscript(mode: transcriptMode, epoch: transcriptEpoch, truncated: transcriptTruncated, trimFront: transcriptTrimFront, baseCount: transcriptBaseCount, messages: transcriptMessages), 5 + transcriptPayloadLen)
}

private struct DecodedChatMessageCandidate {
    let message: Wire.ChatMessage
    let nextOffset: Int
}

private struct DecodedToolPreview {
    let kind: UInt8
    let lines: [String]
    let nextOffset: Int
}

private func decodeToolPreview(data: Data, start: Int, end: Int) throws -> DecodedToolPreview {
    guard end >= start + 3 else { throw ProtocolDecodeError.malformed }
    let previewKind = data[start]
    let lineCount = Int(try readU16(data, start + 1))
    var pos = start + 3
    var previewLines: [String] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, lineCount)
    previewLines.reserveCapacity(lineCount)
    for _ in 0..<lineCount {
        guard end >= pos + 2 else { throw ProtocolDecodeError.malformed }
        let lineLen = Int(try readU16(data, pos))
        guard end >= pos + 2 + lineLen else { throw ProtocolDecodeError.malformed }
        let line = try readRequiredUTF8(data[(pos + 2)..<(pos + 2 + lineLen)])
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        previewLines.append(line)
        pos += 2 + lineLen
    }
    return DecodedToolPreview(kind: previewKind, lines: previewLines, nextOffset: pos)
}

private func decodeAgentStyledLines(data: Data, start: Int, end: Int) throws -> ([[Wire.StyledTextRun]], Int) {
    guard end >= start + 2 else { throw ProtocolDecodeError.malformed }
    let lineCount = Int(try readU16(data, start))
    var lines: [[Wire.StyledTextRun]] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, lineCount)
    lines.reserveCapacity(lineCount)
    var pos = start + 2
    for _ in 0..<lineCount {
        guard end >= pos + 2 else { throw ProtocolDecodeError.malformed }
        let runCount = Int(try readU16(data, pos))
        var runs: [Wire.StyledTextRun] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, runCount)
        runs.reserveCapacity(runCount)
        pos += 2
        for _ in 0..<runCount {
            guard end >= pos + 9 else { throw ProtocolDecodeError.malformed }
            let textLen = Int(try readU16(data, pos))
            guard end >= pos + 2 + textLen + 7 else { throw ProtocolDecodeError.malformed }
            let runText = try readRequiredUTF8(data[(pos + 2)..<(pos + 2 + textLen)])
            let fgOff = pos + 2 + textLen
            let flags = data[fgOff + 6]
            var nextRunPos = fgOff + 7
            var linkURL: String? = nil
            if (flags & 0x08) != 0 {
                guard end >= nextRunPos + 2 else { throw ProtocolDecodeError.malformed }
                let urlLen = Int(try readU16(data, nextRunPos))
                guard end >= nextRunPos + 2 + urlLen else { throw ProtocolDecodeError.malformed }
                let decodedLinkURL = try readRequiredUTF8(data[(nextRunPos + 2)..<(nextRunPos + 2 + urlLen)])
                linkURL = decodedLinkURL
                nextRunPos += 2 + urlLen
            }
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            runs.append(Wire.StyledTextRun(
                text: runText,
                fgR: data[fgOff], fgG: data[fgOff + 1], fgB: data[fgOff + 2],
                bgR: data[fgOff + 3], bgG: data[fgOff + 4], bgB: data[fgOff + 5],
                bold: (flags & 0x01) != 0,
                italic: (flags & 0x02) != 0,
                underline: (flags & 0x04) != 0,
                code: (flags & 0x10) != 0,
                linkURL: linkURL
            ))
            pos = nextRunPos
        }
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        lines.append(runs)
    }
    return (lines, pos)
}

private func decodeAgentMarkdownBlocks(data: Data, start: Int, end: Int) throws -> ([Wire.AgentMarkdownBlock], Int) {
    guard end >= start + 2 else { throw ProtocolDecodeError.malformed }
    let blockCount = Int(try readU16(data, start))
    var blocks: [Wire.AgentMarkdownBlock] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, blockCount)
    blocks.reserveCapacity(blockCount)
    var pos = start + 2
    for _ in 0..<blockCount {
        guard end >= pos + 6 else { throw ProtocolDecodeError.malformed }
        let blockID = try readU32(data, pos)
        let rawKind = data[pos + 4]
        let flags = data[pos + 5]
        guard let kind = Wire.AgentMarkdownBlockKind(rawValue: rawKind) else { throw ProtocolDecodeError.malformed }
        pos += 6
        var lines: [[Wire.StyledTextRun]] = []
        var level: UInt8 = 0
        var indent: UInt8 = 0
        var ordered = false
        var ordinal: UInt32 = 0
        var height: UInt8 = 1
        var language = ""
        var label = ""
        var targetPath = ""
        var capabilityFlags: UInt8 = 0

        switch kind {
        case .paragraph, .blockquote:
            (lines, pos) = try decodeAgentStyledLines(data: data, start: pos, end: end)
        case .heading:
            guard end >= pos + 1 else { throw ProtocolDecodeError.malformed }
            level = data[pos]
            (lines, pos) = try decodeAgentStyledLines(data: data, start: pos + 1, end: end)
        case .listItem:
            guard end >= pos + 6 else { throw ProtocolDecodeError.malformed }
            indent = data[pos]
            ordered = data[pos + 1] != 0
            ordinal = try readU32(data, pos + 2)
            (lines, pos) = try decodeAgentStyledLines(data: data, start: pos + 6, end: end)
        case .rule:
            break
        case .spacer:
            guard end >= pos + 1 else { throw ProtocolDecodeError.malformed }
            height = data[pos]
            pos += 1
        case .codeBlock:
            language = try readRequiredString16(data: data, pos: &pos, end: end)
            label = try readRequiredString16(data: data, pos: &pos, end: end)
            targetPath = try readRequiredString16(data: data, pos: &pos, end: end)
            guard end >= pos + 1 else { throw ProtocolDecodeError.malformed }
            capabilityFlags = data[pos]
            pos += 1
            (lines, pos) = try decodeAgentStyledLines(data: data, start: pos, end: end)
        }

        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        blocks.append(Wire.AgentMarkdownBlock(id: blockID, kind: kind, flags: flags, lines: lines, level: level, indent: indent, ordered: ordered, ordinal: ordinal, height: height, language: language, label: label, targetPath: targetPath, capabilityFlags: capabilityFlags))
    }
    return (blocks, pos)
}

/// Decodes a single chat-message body (no leading id) with an externally supplied
/// `beamId`. The 0x86 `gui_agent_transcript` stream frames each entry as
/// `<<id::32, body_len::32, body>>`, carrying the id and length separately.
private func decodeChatMessageBodyCandidates(data: Data, beamId: UInt32, bodyStart: Int, end: Int, detail: GeneratedProtocol.AgentTranscriptEntryDetails?) throws -> [DecodedChatMessageCandidate] {
    guard bodyStart + 1 <= end else { throw ProtocolDecodeError.malformed }

    let encodedKind = data[bodyStart]
    let msgType: UInt8
    let pos: Int
    let retainedOffer: Wire.RetainedOutputOffer?
    let sourceOffer: Wire.TranscriptSourceOffer?
    let folderRecovery: Wire.FolderRecoveryOffer?
    switch encodedKind {
    case 0x0B, 0x0C:
        guard beamId != 0, end >= bodyStart + 17 else { throw ProtocolDecodeError.malformed }
        msgType = encodedKind == 0x0B ? 0x04 : 0x08
        pos = bodyStart + 16
        retainedOffer = Wire.RetainedOutputOffer(high: try readU64(data, bodyStart + 1), low: try readU64(data, bodyStart + 9))
        folderRecovery = nil
        sourceOffer = nil
    case 0x0D: // plain tool with a working-folder recovery offer
        guard beamId != 0, end >= bodyStart + 17 else { throw ProtocolDecodeError.malformed }
        let high = try readU64(data, bodyStart + 1)
        let low = try readU64(data, bodyStart + 9)
        guard high != 0 || low != 0 else { throw ProtocolDecodeError.malformed }
        var payloadStart = bodyStart + 17
        let label = try readRequiredString16(data: data, pos: &payloadStart, end: end)
        let keyHint = try readRequiredString16(data: data, pos: &payloadStart, end: end)
        folderRecovery = Wire.FolderRecoveryOffer(high: high, low: low, label: label, keyHint: keyHint)
        retainedOffer = nil
        msgType = 0x04
        pos = payloadStart - 1 // The plain tool decoder reads status at pos + 1.
        sourceOffer = nil
    case 0x0E, 0x0F:
        guard beamId != 0, end >= bodyStart + 17 else { throw ProtocolDecodeError.malformed }
        let high = try readU64(data, bodyStart + 1)
        let low = try readU64(data, bodyStart + 9)
        guard high != 0 || low != 0 else { throw ProtocolDecodeError.malformed }
        var payloadStart = bodyStart + 17
        let label = try readRequiredString16(data: data, pos: &payloadStart, end: end)
        guard !label.isEmpty, payloadStart < end else { throw ProtocolDecodeError.malformed }
        sourceOffer = Wire.TranscriptSourceOffer(high: high, low: low, label: label)
        let presence = data[payloadStart]
        payloadStart += 1
        switch presence {
        case 0:
            retainedOffer = nil
        case 1:
            guard end >= payloadStart + 16 else { throw ProtocolDecodeError.malformed }
            let retainedHigh = try readU64(data, payloadStart)
            let retainedLow = try readU64(data, payloadStart + 8)
            guard retainedHigh != 0 || retainedLow != 0 else { throw ProtocolDecodeError.malformed }
            retainedOffer = Wire.RetainedOutputOffer(high: retainedHigh, low: retainedLow)
            payloadStart += 16
        default:
            throw ProtocolDecodeError.malformed
        }
        folderRecovery = nil
        msgType = encodedKind == 0x0E ? 0x04 : 0x08
        pos = payloadStart - 1
    default:
        msgType = encodedKind
        pos = bodyStart
        retainedOffer = nil
        folderRecovery = nil
        sourceOffer = nil
    }

    if let detail {
        guard beamId != 0, detail.hasDiff <= 1 else { throw ProtocolDecodeError.malformed }
        let hasToolDetails = detail.hasDiff != 0 || detail.startedAtUnixMs != 0
            || !detail.stopKey.isEmpty || !detail.editFilename.isEmpty
        if hasToolDetails && msgType != 0x04 && msgType != 0x08 && msgType != 0x09 {
            throw ProtocolDecodeError.malformed
        }
        if detail.footerKind == 1 && msgType != 0x09 { throw ProtocolDecodeError.malformed }
    }
    let diffCounts: Wire.LineDiffCounts? = detail.flatMap {
        $0.hasDiff == 1 ? .init(added: $0.linesAdded, removed: $0.linesRemoved) : nil
    }
    let startedAt = detail.flatMap { $0.startedAtUnixMs == 0 ? nil : $0.startedAtUnixMs }
    let stopKey = detail.flatMap { $0.stopKey.isEmpty ? nil : $0.stopKey }

    switch msgType {
    case 0x01: // user
        guard end >= pos + 5 else { throw ProtocolDecodeError.malformed }
        let tLen = Int(try readU32(data, pos + 1))
        guard end >= pos + 5 + tLen else { throw ProtocolDecodeError.malformed }
        let t = try readRequiredUTF8(data[(pos + 5)..<(pos + 5 + tLen)])
        return [DecodedChatMessageCandidate(message: Wire.ChatMessage(beamId: beamId, content: .user(text: t)), nextOffset: pos + 5 + tLen)]

    case 0x10: // a message sent now, drawn inside the reply that read it
        guard end >= pos + 5 else { throw ProtocolDecodeError.malformed }
        let tLen = Int(try readU32(data, pos + 1))
        guard end >= pos + 5 + tLen else { throw ProtocolDecodeError.malformed }
        let t = try readRequiredUTF8(data[(pos + 5)..<(pos + 5 + tLen)])
        return [DecodedChatMessageCandidate(message: Wire.ChatMessage(beamId: beamId, content: .sentNow(text: t)), nextOffset: pos + 5 + tLen)]

    case 0x02: // assistant
        guard end >= pos + 5 else { throw ProtocolDecodeError.malformed }
        let tLen = Int(try readU32(data, pos + 1))
        guard end >= pos + 5 + tLen else { throw ProtocolDecodeError.malformed }
        let t = try readRequiredUTF8(data[(pos + 5)..<(pos + 5 + tLen)])
        return [DecodedChatMessageCandidate(message: Wire.ChatMessage(beamId: beamId, content: .assistant(text: t)), nextOffset: pos + 5 + tLen)]

    case 0x03: // thinking
        guard end >= pos + 10 else { throw ProtocolDecodeError.malformed }
        let collapsed = data[pos + 1] != 0
        let tLen = Int(try readU32(data, pos + 2))
        guard tLen <= end - (pos + 10) else { throw ProtocolDecodeError.malformed }
        let textEnd = pos + 6 + tLen
        let t = try readRequiredUTF8(data[(pos + 6)..<textEnd])
        let durationMs = try readU32(data, textEnd)
        return [DecodedChatMessageCandidate(message: Wire.ChatMessage(beamId: beamId, content: .thinking(text: t, collapsed: collapsed, durationMs: durationMs)), nextOffset: textEnd + 4)]

    case 0x04: // tool_call
        guard end >= pos + 10 else { throw ProtocolDecodeError.malformed }
        let tcStatus = data[pos + 1]
        let isError = data[pos + 2] != 0
        let tcCollapsed = data[pos + 3] != 0
        let duration = try readU32(data, pos + 4)
        var toolPos = pos + 8
        let name = try readRequiredString16(data: data, pos: &toolPos, end: end)
        let summary = try readRequiredString16(data: data, pos: &toolPos, end: end)
        guard end >= toolPos + 1 else { throw ProtocolDecodeError.malformed }
        let stepState = data[toolPos]
        toolPos += 1
        let step = Wire.ToolStep(text: try readRequiredString16(data: data, pos: &toolPos, end: end), state: stepState, folderRecovery: folderRecovery, diffCounts: diffCounts, startedAtUnixMs: startedAt, stopKey: stopKey)
        guard end >= toolPos + 4 else { throw ProtocolDecodeError.malformed }
        let resultLen = Int(try readU32(data, toolPos))
        let resultStart = toolPos + 4
        let baseOffset = resultStart + resultLen
        guard end >= baseOffset else { throw ProtocolDecodeError.malformed }
        let result = try readRequiredUTF8(data[resultStart..<baseOffset])
        var candidates: [DecodedChatMessageCandidate] = []
        if end > baseOffset {
            let autoApprovedScope = data[baseOffset]
            if autoApprovedScope <= 2 {
                let messageWithAuto = Wire.ChatMessage(beamId: beamId, content: .toolCall(name: name, summary: summary, status: tcStatus, isError: isError, collapsed: tcCollapsed, autoApprovedScope: autoApprovedScope, durationMs: duration, result: result, previewKind: 0, previewLines: [], step: step), retainedOutputOffer: retainedOffer, sourceOffer: sourceOffer)
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                candidates.append(DecodedChatMessageCandidate(message: messageWithAuto, nextOffset: baseOffset + 1))
                if end > baseOffset + 1,
                   let preview = try? FrameDecodeAccounting.withCheckpoint({
                       try decodeToolPreview(data: data, start: baseOffset + 1, end: end)
                   }) {
                    let messageWithPreview = Wire.ChatMessage(beamId: beamId, content: .toolCall(name: name, summary: summary, status: tcStatus, isError: isError, collapsed: tcCollapsed, autoApprovedScope: autoApprovedScope, durationMs: duration, result: result, previewKind: preview.kind, previewLines: preview.lines, step: step), retainedOutputOffer: retainedOffer, sourceOffer: sourceOffer)
                    try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                    candidates.append(DecodedChatMessageCandidate(message: messageWithPreview, nextOffset: preview.nextOffset))
                }
            }
        }
        if sourceOffer != nil { return candidates }
        let messageWithoutAuto = Wire.ChatMessage(beamId: beamId, content: .toolCall(name: name, summary: summary, status: tcStatus, isError: isError, collapsed: tcCollapsed, autoApprovedScope: 0, durationMs: duration, result: result, previewKind: 0, previewLines: [], step: step), retainedOutputOffer: retainedOffer)
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        candidates.append(DecodedChatMessageCandidate(message: messageWithoutAuto, nextOffset: baseOffset))
        return candidates

    case 0x05: // system
        guard end >= pos + 6 else { throw ProtocolDecodeError.malformed }
        let isError = data[pos + 1] != 0
        let tLen = Int(try readU32(data, pos + 2))
        guard end >= pos + 6 + tLen else { throw ProtocolDecodeError.malformed }
        let t = try readRequiredUTF8(data[(pos + 6)..<(pos + 6 + tLen)])
        return [DecodedChatMessageCandidate(message: Wire.ChatMessage(beamId: beamId, content: .system(text: t, isError: isError)), nextOffset: pos + 6 + tLen)]

    case 0x06: // usage
        guard end >= pos + 21 else { throw ProtocolDecodeError.malformed }
        let inp = try readU32(data, pos + 1)
        let outp = try readU32(data, pos + 5)
        let cacheR = try readU32(data, pos + 9)
        let cacheW = try readU32(data, pos + 13)
        let costM = try readU32(data, pos + 17)
        return [DecodedChatMessageCandidate(message: Wire.ChatMessage(beamId: beamId, content: .usage(input: inp, output: outp, cacheRead: cacheR, cacheWrite: cacheW, costMicros: costM)), nextOffset: pos + 21)]

    case 0x07: // styled_assistant
        guard end >= pos + 3 else { throw ProtocolDecodeError.malformed }
        let lineCount = Int(try readU16(data, pos + 1))
        var lines: [[Wire.StyledTextRun]] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, lineCount)
        lines.reserveCapacity(lineCount)
        var rPos = pos + 3
        for _ in 0..<lineCount {
            guard end >= rPos + 2 else { throw ProtocolDecodeError.malformed }
            let runCount = Int(try readU16(data, rPos))
            var runs: [Wire.StyledTextRun] = []
            try FrameDecodeAccounting.reserve(.arrayEntries, runCount)
            runs.reserveCapacity(runCount)
            rPos += 2
            for _ in 0..<runCount {
                guard end >= rPos + 9 else { throw ProtocolDecodeError.malformed }
                let textLen = Int(try readU16(data, rPos))
                guard end >= rPos + 2 + textLen + 7 else { throw ProtocolDecodeError.malformed }
                let runText = try readRequiredUTF8(data[(rPos + 2)..<(rPos + 2 + textLen)])
                let fgOff = rPos + 2 + textLen
                let fgR = data[fgOff]
                let fgG = data[fgOff + 1]
                let fgB = data[fgOff + 2]
                let bgR = data[fgOff + 3]
                let bgG = data[fgOff + 4]
                let bgB = data[fgOff + 5]
                let flags = data[fgOff + 6]
                var nextRunPos = fgOff + 7
                var linkURL: String? = nil
                if (flags & 0x08) != 0 {
                    guard end >= nextRunPos + 2 else { throw ProtocolDecodeError.malformed }
                    let urlLen = Int(try readU16(data, nextRunPos))
                    guard end >= nextRunPos + 2 + urlLen else { throw ProtocolDecodeError.malformed }
                    let decodedLinkURL = try readRequiredUTF8(data[(nextRunPos + 2)..<(nextRunPos + 2 + urlLen)])
                    linkURL = decodedLinkURL
                    nextRunPos += 2 + urlLen
                }
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                runs.append(Wire.StyledTextRun(
                    text: runText,
                    fgR: fgR, fgG: fgG, fgB: fgB,
                    bgR: bgR, bgG: bgG, bgB: bgB,
                    bold: (flags & 0x01) != 0,
                    italic: (flags & 0x02) != 0,
                    underline: (flags & 0x04) != 0,
                    code: (flags & 0x10) != 0,
                    linkURL: linkURL
                ))
                rPos = nextRunPos
            }
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            lines.append(runs)
        }
        return [DecodedChatMessageCandidate(message: Wire.ChatMessage(beamId: beamId, content: .styledAssistant(lines: lines)), nextOffset: rPos)]

    case 0x08: // styled_tool_call
        guard end >= pos + 10 else { throw ProtocolDecodeError.malformed }
        let stcStatus = data[pos + 1]
        let stcIsError = data[pos + 2] != 0
        let stcCollapsed = data[pos + 3] != 0
        let stcDuration = try readU32(data, pos + 4)
        var stcNamePos = pos + 8
        let stcName = try readRequiredString16(data: data, pos: &stcNamePos, end: end)
        let stcSummary = try readRequiredString16(data: data, pos: &stcNamePos, end: end)
        guard end >= stcNamePos + 1 else { throw ProtocolDecodeError.malformed }
        let stcStepState = data[stcNamePos]
        stcNamePos += 1
        let stcStep = Wire.ToolStep(text: try readRequiredString16(data: data, pos: &stcNamePos, end: end), state: stcStepState, diffCounts: diffCounts, startedAtUnixMs: startedAt, stopKey: stopKey)
        guard end >= stcNamePos + 2 else { throw ProtocolDecodeError.malformed }
        let stcLineCount = Int(try readU16(data, stcNamePos))
        var stcLines: [[Wire.StyledTextRun]] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, stcLineCount)
        stcLines.reserveCapacity(stcLineCount)
        var stcPos = stcNamePos + 2
        for _ in 0..<stcLineCount {
            guard end >= stcPos + 2 else { throw ProtocolDecodeError.malformed }
            let runCount = Int(try readU16(data, stcPos))
            var runs: [Wire.StyledTextRun] = []
            try FrameDecodeAccounting.reserve(.arrayEntries, runCount)
            runs.reserveCapacity(runCount)
            stcPos += 2
            for _ in 0..<runCount {
                guard end >= stcPos + 9 else { throw ProtocolDecodeError.malformed }
                let textLen = Int(try readU16(data, stcPos))
                guard end >= stcPos + 2 + textLen + 7 else { throw ProtocolDecodeError.malformed }
                let runText = try readRequiredUTF8(data[(stcPos + 2)..<(stcPos + 2 + textLen)])
                let fgOff = stcPos + 2 + textLen
                let flags = data[fgOff + 6]
                var nextRunPos = fgOff + 7
                var linkURL: String? = nil
                if (flags & 0x08) != 0 {
                    guard end >= nextRunPos + 2 else { throw ProtocolDecodeError.malformed }
                    let urlLen = Int(try readU16(data, nextRunPos))
                    guard end >= nextRunPos + 2 + urlLen else { throw ProtocolDecodeError.malformed }
                    let decodedLinkURL = try readRequiredUTF8(data[(nextRunPos + 2)..<(nextRunPos + 2 + urlLen)])
                    linkURL = decodedLinkURL
                    nextRunPos += 2 + urlLen
                }
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                runs.append(Wire.StyledTextRun(
                    text: runText,
                    fgR: data[fgOff], fgG: data[fgOff + 1], fgB: data[fgOff + 2],
                    bgR: data[fgOff + 3], bgG: data[fgOff + 4], bgB: data[fgOff + 5],
                    bold: (flags & 0x01) != 0,
                    italic: (flags & 0x02) != 0,
                    underline: (flags & 0x04) != 0,
                    code: (flags & 0x10) != 0,
                    linkURL: linkURL
                ))
                stcPos = nextRunPos
            }
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            stcLines.append(runs)
        }
        let stcBaseOffset = stcPos
        guard end >= stcBaseOffset else { throw ProtocolDecodeError.malformed }
        var stcCandidates: [DecodedChatMessageCandidate] = []
        if end > stcBaseOffset {
            let stcAutoApprovedScope = data[stcBaseOffset]
            if stcAutoApprovedScope <= 2 {
                let stcMessageWithAuto = Wire.ChatMessage(beamId: beamId, content: .styledToolCall(name: stcName, summary: stcSummary, status: stcStatus, isError: stcIsError, collapsed: stcCollapsed, autoApprovedScope: stcAutoApprovedScope, durationMs: stcDuration, resultLines: stcLines, previewKind: 0, previewLines: [], step: stcStep), retainedOutputOffer: retainedOffer, sourceOffer: sourceOffer)
                try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                stcCandidates.append(DecodedChatMessageCandidate(message: stcMessageWithAuto, nextOffset: stcBaseOffset + 1))
                if end > stcBaseOffset + 1,
                   let stcPreview = try? FrameDecodeAccounting.withCheckpoint({
                       try decodeToolPreview(data: data, start: stcBaseOffset + 1, end: end)
                   }) {
                    let stcMessageWithPreview = Wire.ChatMessage(beamId: beamId, content: .styledToolCall(name: stcName, summary: stcSummary, status: stcStatus, isError: stcIsError, collapsed: stcCollapsed, autoApprovedScope: stcAutoApprovedScope, durationMs: stcDuration, resultLines: stcLines, previewKind: stcPreview.kind, previewLines: stcPreview.lines, step: stcStep), retainedOutputOffer: retainedOffer, sourceOffer: sourceOffer)
                    try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                    stcCandidates.append(DecodedChatMessageCandidate(message: stcMessageWithPreview, nextOffset: stcPreview.nextOffset))
                }
            }
        }
        if sourceOffer != nil { return stcCandidates }
        let stcMessageWithoutAuto = Wire.ChatMessage(beamId: beamId, content: .styledToolCall(name: stcName, summary: stcSummary, status: stcStatus, isError: stcIsError, collapsed: stcCollapsed, autoApprovedScope: 0, durationMs: stcDuration, resultLines: stcLines, previewKind: 0, previewLines: [], step: stcStep), retainedOutputOffer: retainedOffer)
        try FrameDecodeAccounting.reserve(.arrayEntries, 1)
        stcCandidates.append(DecodedChatMessageCandidate(message: stcMessageWithoutAuto, nextOffset: stcBaseOffset))
        return stcCandidates

    case 0x0A: // assistant_markdown
        let (blocks, next) = try decodeAgentMarkdownBlocks(data: data, start: pos + 1, end: end)
        return [DecodedChatMessageCandidate(message: Wire.ChatMessage(beamId: beamId, content: .assistantMarkdown(blocks: blocks)), nextOffset: next)]

    case 0x09: // approval_tool_call
        guard end >= pos + 8 else { throw ProtocolDecodeError.malformed }
        var approvalHeaderPos = pos + 2
        let name = try readRequiredString16(data: data, pos: &approvalHeaderPos, end: end)
        let summary = try readRequiredString16(data: data, pos: &approvalHeaderPos, end: end)
        let toolCallId = try readRequiredString16(data: data, pos: &approvalHeaderPos, end: end)
        let sessionId = try readRequiredString16(data: data, pos: &approvalHeaderPos, end: end)
        let requestId = try readRequiredString16(data: data, pos: &approvalHeaderPos, end: end)
        guard !toolCallId.isEmpty, !sessionId.isEmpty, !requestId.isEmpty else { throw ProtocolDecodeError.malformed }
        guard end >= approvalHeaderPos + 3 else { throw ProtocolDecodeError.malformed }
        let previewKind = data[approvalHeaderPos]
        let lineCount = Int(try readU16(data, approvalHeaderPos + 1))
        var approvalPos = approvalHeaderPos + 3
        var previewLines: [String] = []
        try FrameDecodeAccounting.reserve(.arrayEntries, lineCount)
        previewLines.reserveCapacity(lineCount)
        for _ in 0..<lineCount {
            guard end >= approvalPos + 2 else { throw ProtocolDecodeError.malformed }
            let lineLen = Int(try readU16(data, approvalPos))
            guard end >= approvalPos + 2 + lineLen else { throw ProtocolDecodeError.malformed }
            let line = try readRequiredUTF8(data[(approvalPos + 2)..<(approvalPos + 2 + lineLen)])
            try FrameDecodeAccounting.reserve(.arrayEntries, 1)
            previewLines.append(line)
            approvalPos += 2 + lineLen
        }
        let filename = detail.flatMap { $0.editFilename.isEmpty ? nil : $0.editFilename }
        let offer = try decodeApprovalOffer(data: data, pos: &approvalPos, end: end, filename: filename, diffCounts: diffCounts)
        return [DecodedChatMessageCandidate(message: Wire.ChatMessage(beamId: beamId, content: .approvalToolCall(name: name, summary: summary, toolCallId: toolCallId, sessionId: sessionId, requestId: requestId, previewKind: previewKind, previewLines: previewLines, offer: offer)), nextOffset: approvalPos)]

    default:
        throw ProtocolDecodeError.malformed
    }
}

/// Reads what an approval card asks for and its controls, all authored by the BEAM: access lines, the rule text, each action's key, decision byte and label, then the key hint (empty while the card's keys answer it).
/// A missing key or a decision byte the protocol does not define is malformed, so the card never shows a control that sends nothing the BEAM accepts.
private func decodeApprovalOffer(data: Data, pos: inout Int, end: Int, filename: String?, diffCounts: Wire.LineDiffCounts?) throws -> Wire.ApprovalOffer {
    guard end >= pos + 2 else { throw ProtocolDecodeError.malformed }
    let accessCount = Int(try readU16(data, pos))
    pos += 2
    var accessLines: [String] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, accessCount)
    accessLines.reserveCapacity(accessCount)
    for _ in 0..<accessCount {
        accessLines.append(try readRequiredString16(data: data, pos: &pos, end: end))
    }
    let ruleText = try readRequiredString16(data: data, pos: &pos, end: end)
    guard end >= pos + 1 else { throw ProtocolDecodeError.malformed }
    let actionCount = Int(data[pos])
    pos += 1
    var actions: [Wire.ApprovalAction] = []
    try FrameDecodeAccounting.reserve(.arrayEntries, actionCount)
    actions.reserveCapacity(actionCount)
    for _ in 0..<actionCount {
        let key = try readString8(data: data, pos: &pos, end: end)
        guard !key.isEmpty, end >= pos + 1 else { throw ProtocolDecodeError.malformed }
        let decision = try approvalDecision(wire: data[pos])
        pos += 1
        let label = try readRequiredString16(data: data, pos: &pos, end: end)
        actions.append(Wire.ApprovalAction(key: key, decision: decision, label: label))
    }
    let hintKeys = try readString16(data: data, pos: &pos, end: end)
    let hintAction = try readString16(data: data, pos: &pos, end: end)
    let keyHint = hintKeys.isEmpty ? nil : AgentComposerHint(keys: hintKeys, action: hintAction)
    return Wire.ApprovalOffer(accessLines: accessLines, ruleText: ruleText, actions: actions, keyHint: keyHint, filename: filename, diffCounts: diffCounts)
}

/// The semantic decision for a wire `agent_approval_decision` byte; 0 and unknown values are malformed.
private func approvalDecision(wire byte: UInt8) throws -> AgentApprovalDecision {
    switch GeneratedProtocol.AgentApprovalDecision(rawValue: byte) {
    case .approve: .approve
    case .approveSession: .approveSession
    case .approveTurn: .approveTurn
    case .reject: .reject
    case .approveRuleSession: .approveRuleSession
    case .approveRuleProject: .approveRuleProject
    default: throw ProtocolDecodeError.malformed
    }
}
