import Foundation

func decodeGUIAgentChatCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    // Sectioned format: opcode(1) + section_count(1) + sections...
    // Hidden: opcode(1) + 0(1)
    guard data.count >= rest + 1 else { throw ProtocolDecodeError.malformed }
    let chatSectionCount = Int(data[rest])
    if chatSectionCount == 0 {
        return (.guiAgentChat(visible: false, status: .idle, model: "", thinkingLevel: "", prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0, promptMode: .normal, promptVisibleRows: 1, promptCompletion: nil, pendingToolName: nil, pendingToolSummary: ""), 2)
    }
    var chatPos = rest + 1
    var chatVisible = false
    var chatStatus: UInt8 = 0
    var chatModel = ""
    var chatTitle = ""
    var chatContextUsage: AgentContextUsage?
    var chatPendingModelChange = ""
    var chatThinkingOptions: [AgentThinkingOption] = []
    var chatPaneLabel: AgentPaneLabel = .none
    var chatPaneTarget: AgentPaneTarget?
    var replyChrome: AgentChatReplyChrome?
    var chatModelPill = ""
    var chatThinkingLevel = ""
    var chatPrompt = ""
    var promptLineCount: UInt8 = 1
    var promptCursorLine: UInt16 = 0
    var promptCursorCol: UInt16 = 0
    var promptVimMode: UInt8 = 0
    var promptFocused = false
    var promptVisibleRows: UInt8 = 1
    var promptCompletion: Wire.PromptCompletion? = nil
    var pendingToolName: String? = nil
    var pendingToolSummary: String = ""
    var draftAttachmentCount: UInt8 = 0
    var draftAttachmentOffer: UInt64 = 0
    var question: AgentQuestionOffer?
    var stopTarget: AgentStopTarget?
    var stopKeyHint: String?
    var continueTarget: AgentStopTarget?
    var promptPresentation: UInt64?
    var queueTarget: AgentQueueTarget?
    var lifecycle: AgentChatLifecycle = .conversation
    var composerHints: [AgentComposerHint] = []

    for _ in 0..<chatSectionCount {
        guard data.count >= chatPos + 3 else { throw ProtocolDecodeError.malformed }
        let csId = data[chatPos]
        let csLen = Int(try readU16(data, chatPos + 1))
        let csStart = chatPos + 3
        guard data.count >= csStart + csLen else { throw ProtocolDecodeError.malformed }

        switch csId {
        case 0x01: // Header: visible(1) + status(1)
            guard csLen >= 2 else { break }
            chatVisible = data[csStart] != 0
            chatStatus = data[csStart + 1]

        case 0x02: // Model: model_len(2) + model
            guard csLen >= 2 else { break }
            let mLen = Int(try readU16(data, csStart))
            if csLen >= 2 + mLen { chatModel = try decodeUTF8(data[(csStart + 2)..<(csStart + 2 + mLen)]) ?? "" }

        case 0x03: // Prompt: prompt_len(2) + prompt + line_count(1) + cursor_line(2) + cursor_col(2) + vim_mode(1) + visible_rows(1)
            guard csLen >= 2 else { break }
            let pLen = Int(try readU16(data, csStart))
            if csLen >= 2 + pLen { chatPrompt = try decodeUTF8(data[(csStart + 2)..<(csStart + 2 + pLen)]) ?? "" }
            let metaStart = csStart + 2 + pLen
            if csLen >= 2 + pLen + 7 {
                promptLineCount = data[metaStart]
                promptCursorLine = try readU16(data, metaStart + 1)
                promptCursorCol = try readU16(data, metaStart + 3)
                promptVimMode = data[metaStart + 5]
                promptVisibleRows = data[metaStart + 6]
            }

        case 0x08: // Thinking level: level_len(2) + level
            guard csLen >= 2 else { break }
            let tLen = Int(try readU16(data, csStart))
            if csLen >= 2 + tLen { chatThinkingLevel = try decodeUTF8(data[(csStart + 2)..<(csStart + 2 + tLen)]) ?? "" }

        case 0x07: // Completion: visible(1) [type(1) selected(1) anchor_line(2) anchor_col(2) count(1) candidates... note]; a candidate is name, detail, id, tag, group (string16 each), then match_count(1) and u16 matches
            guard csLen >= 1 else { break }
            let hasCompletion = data[csStart] != 0
            if hasCompletion, csLen >= 8 {
                let compType = data[csStart + 1]
                let compSelected = data[csStart + 2]
                let compAnchorLine = try readU16(data, csStart + 3)
                let compAnchorCol = try readU16(data, csStart + 5)
                let compCount = Int(data[csStart + 7])
                let csEnd = csStart + csLen
                var cp = csStart + 8
                // Each field is a string16; a truncated section ends the list where it breaks.
                func field() throws -> String? {
                    guard cp + 2 <= csEnd else { return nil }
                    let len = Int(try readU16(data, cp))
                    guard cp + 2 + len <= csEnd else { return nil }
                    defer { cp += 2 + len }
                    return try decodeUTF8(data[(cp + 2)..<(cp + 2 + len)]) ?? ""
                }
                // Match positions: a u8 count, then a u16 grapheme index of the name each.
                func matches() throws -> [UInt16]? {
                    guard cp + 1 <= csEnd else { return nil }
                    let count = Int(data[cp])
                    guard cp + 1 + count * 2 <= csEnd else { return nil }
                    try FrameDecodeAccounting.reserve(.arrayEntries, count)
                    var positions: [UInt16] = []
                    positions.reserveCapacity(count)
                    for index in 0..<count {
                        positions.append(try readU16(data, cp + 1 + index * 2))
                    }
                    cp += 1 + count * 2
                    return positions
                }
                var candidates: [Wire.PromptCompletion.Candidate] = []
                for _ in 0..<compCount {
                    guard let name = try field(), let detail = try field(), let id = try field(), let tag = try field(),
                          let group = try field(), let positions = try matches() else { break }
                    try FrameDecodeAccounting.reserve(.arrayEntries, 1)
                    candidates.append(Wire.PromptCompletion.Candidate(name: name, detail: detail, id: id, tag: tag, group: group, matches: positions))
                }
                let note = candidates.count == compCount ? (try field() ?? "") : ""
                promptCompletion = Wire.PromptCompletion(type: compType, selected: compSelected, anchorLine: compAnchorLine, anchorCol: compAnchorCol, candidates: candidates, note: note)
            }

        case 0x04: // Pending: same format as before (has_pending(1) [name_len(2) name summary_len(2) summary])
            guard csLen >= 1 else { break }
            let hasPending = data[csStart] != 0
            if hasPending, csLen >= 3 {
                var pp = csStart + 1
                let pnLen = Int(try readU16(data, pp)); pp += 2
                guard pp + pnLen + 2 <= csStart + csLen else { break }
                pendingToolName = try decodeUTF8(data[pp..<(pp + pnLen)]) ?? ""
                pp += pnLen
                let psLen = Int(try readU16(data, pp)); pp += 2
                guard pp + psLen <= csStart + csLen else { break }
                pendingToolSummary = try decodeUTF8(data[pp..<(pp + psLen)]) ?? ""
            }

        case 0x09:
            guard csLen == 1 else { throw ProtocolDecodeError.malformed }
            promptFocused = data[csStart] != 0

        case 0x0A:
            guard csLen == 9 else { break }
            draftAttachmentCount = data[csStart]
            draftAttachmentOffer = try readU64(data, csStart + 1)

        case 0x0B:
            let end = csStart + csLen
            guard question == nil, csLen >= 11 else { throw ProtocolDecodeError.malformed }
            let offer = try readU64(data, csStart)
            let focused = data[csStart + 8] != 0
            let step = data[csStart + 9]
            let stepCount = Int(data[csStart + 10])
            guard offer != 0, data[csStart + 8] <= 1, (1...4).contains(stepCount),
                  Int(step) <= stepCount, stepCount != 1 || step == 0 else {
                throw ProtocolDecodeError.malformed
            }
            var pos = csStart + 11
            try FrameDecodeAccounting.reserve(.arrayEntries, stepCount)
            var steps: [AgentQuestionOffer.Step] = []
            steps.reserveCapacity(stepCount)
            for _ in 0..<stepCount {
                let header = try readString16(data: data, pos: &pos, end: end)
                guard header.utf8.count <= 64, pos < end, data[pos] <= 1 else { throw ProtocolDecodeError.malformed }
                steps.append(.init(header: header, answered: data[pos] != 0))
                pos += 1
            }
            let prompt = try readString16(data: data, pos: &pos, end: end)
            guard prompt.utf8.count <= 4096, end - pos >= 2, data[pos] <= 1 else {
                throw ProtocolDecodeError.malformed
            }
            let multiSelect = data[pos] != 0
            let optionCount = Int(data[pos + 1])
            pos += 2
            guard optionCount <= 8 else { throw ProtocolDecodeError.malformed }
            try FrameDecodeAccounting.reserve(.arrayEntries, optionCount)
            var options: [AgentQuestionOffer.Option] = []
            options.reserveCapacity(optionCount)
            for _ in 0..<optionCount {
                let label = try readString16(data: data, pos: &pos, end: end)
                let description = try readString16(data: data, pos: &pos, end: end)
                guard !label.isEmpty, label.utf8.count <= 256, description.utf8.count <= 4096,
                      end - pos >= 2, data[pos] <= 1, data[pos + 1] <= 1 else {
                    throw ProtocolDecodeError.malformed
                }
                options.append(.init(label: label, description: description,
                                     recommended: data[pos] != 0, checked: data[pos + 1] != 0))
                pos += 2
            }
            guard pos < end else { throw ProtocolDecodeError.malformed }
            let highlight = data[pos]
            pos += 1
            let typed = try readString16(data: data, pos: &pos, end: end)
            guard typed.utf8.count <= 4096, end - pos >= 3, data[pos] <= 1 else {
                throw ProtocolDecodeError.malformed
            }
            let editing = data[pos] != 0
            let cursor = try readU16(data, pos + 1)
            pos += 3
            let submitLabel = try readString16(data: data, pos: &pos, end: end)
            let queueNote = try readString16(data: data, pos: &pos, end: end)
            guard pos == end, Int(highlight) <= optionCount,
                  !editing || (focused && Int(highlight) == optionCount), Int(cursor) <= typed.unicodeScalars.count,
                  submitLabel.utf8.count <= 128, queueNote.utf8.count <= 128 else {
                throw ProtocolDecodeError.malformed
            }
            question = AgentQuestionOffer(offer: offer, focused: focused, step: step, steps: steps,
                                          prompt: prompt, multiSelect: multiSelect, options: options,
                                          highlight: highlight, typed: typed, editing: editing,
                                          cursor: cursor, submitLabel: submitLabel, queueNote: queueNote)

        case 0x0C:
            let end = csStart + csLen
            var pos = csStart
            let sessionID = try readString16(data: data, pos: &pos, end: end)
            let requestID = try readString16(data: data, pos: &pos, end: end)
            guard stopTarget == nil, !sessionID.isEmpty, !requestID.isEmpty, pos == end else {
                throw ProtocolDecodeError.malformed
            }
            stopTarget = AgentStopTarget(sessionID: sessionID, requestID: requestID)

        case 0x0D:
            guard promptPresentation == nil, csLen == 8 else { throw ProtocolDecodeError.malformed }
            promptPresentation = try readU64(data, csStart)

        case 0x0E:
            let end = csStart + csLen
            var pos = csStart
            let sessionID = try readString16(data: data, pos: &pos, end: end)
            let requestID = try readString16(data: data, pos: &pos, end: end)
            guard queueTarget == nil, !sessionID.isEmpty, !requestID.isEmpty, end - pos == 8 else {
                throw ProtocolDecodeError.malformed
            }
            let sequence = try readU64(data, pos)
            guard sequence != 0 else { throw ProtocolDecodeError.malformed }
            queueTarget = AgentQueueTarget(turn: AgentStopTarget(sessionID: sessionID, requestID: requestID), sequence: sequence)

        case 0x10: // ComposerHints: count(1), per hint keys(string16) + action(string16)
            var pos = csStart
            let end = csStart + csLen
            guard csLen >= 1 else { throw ProtocolDecodeError.malformed }
            let count = Int(data[pos])
            pos += 1
            try FrameDecodeAccounting.reserve(.arrayEntries, count)
            var hints: [AgentComposerHint] = []
            hints.reserveCapacity(count)
            for _ in 0..<count {
                let keys = try readString16(data: data, pos: &pos, end: end)
                let action = try readString16(data: data, pos: &pos, end: end)
                hints.append(AgentComposerHint(keys: keys, action: action))
            }
            guard pos == end else { throw ProtocolDecodeError.malformed }
            composerHints = hints

        case 0x11:
            let end = csStart + csLen
            var pos = csStart
            let sessionID = try readString16(data: data, pos: &pos, end: end)
            let requestID = try readString16(data: data, pos: &pos, end: end)
            guard continueTarget == nil, !sessionID.isEmpty, !requestID.isEmpty, pos == end else {
                throw ProtocolDecodeError.malformed
            }
            continueTarget = AgentStopTarget(sessionID: sessionID, requestID: requestID)

        case 0x0F:
            var pos = csStart + 1
            let end = csStart + csLen
            guard csLen >= 12 else { throw ProtocolDecodeError.malformed }
            let reason = try readString16(data: data, pos: &pos, end: end)
            guard pos < end else { throw ProtocolDecodeError.malformed }
            let remedyByte = data[pos]
            pos += 1
            let actionLabel = try readString16(data: data, pos: &pos, end: end)
            let keyHint = try readString16(data: data, pos: &pos, end: end)
            let notice = AgentLifecycleNotice(
                headline: try readString16(data: data, pos: &pos, end: end),
                note: try readString16(data: data, pos: &pos, end: end)
            )
            guard pos == end else { throw ProtocolDecodeError.malformed }
            let remedy: AgentStartRemedy?
            switch remedyByte {
            case 0: remedy = nil
            case 1, 2:
                guard let kind = AgentStartRemedy.Kind(rawValue: remedyByte), !actionLabel.isEmpty else { throw ProtocolDecodeError.malformed }
                remedy = AgentStartRemedy(kind: kind, label: actionLabel, keyHint: keyHint)
            default: throw ProtocolDecodeError.malformed
            }
            switch data[csStart] {
            case 1: lifecycle = .starting(notice: notice)
            case 2: lifecycle = .failed(reason: reason, remedy: remedy, notice: notice)
            case 3: lifecycle = .unavailable(notice: notice)
            default: break
            }

        case 0x12:
            let (value, end) = try GeneratedProtocol.decodeGuiAgentChatConversationTitle(data, csStart, csStart + csLen)
            guard end == csStart + csLen else { throw ProtocolDecodeError.malformed }
            chatTitle = value.title

        case 0x13:
            let (value, end) = try GeneratedProtocol.decodeGuiAgentChatContextUsage(data, csStart, csStart + csLen)
            guard end == csStart + csLen else { throw ProtocolDecodeError.malformed }
            chatContextUsage = AgentContextUsage(label: value.label, detail: value.detail)

        case 0x14:
            let (value, end) = try GeneratedProtocol.decodeGuiAgentChatPendingModelChange(data, csStart, csStart + csLen)
            guard end == csStart + csLen else { throw ProtocolDecodeError.malformed }
            chatPendingModelChange = value.label

        case 0x15:
            let (value, end) = try GeneratedProtocol.decodeGuiAgentChatThinkingOptions(data, csStart, csStart + csLen)
            guard end == csStart + csLen else { throw ProtocolDecodeError.malformed }
            chatThinkingOptions = value.options.map { AgentThinkingOption(level: $0.level, label: $0.label) }

        case 0x16:
            let (value, end) = try GeneratedProtocol.decodeGuiAgentChatPaneLabel(data, csStart, csStart + csLen)
            guard end == csStart + csLen else { throw ProtocolDecodeError.malformed }
            chatPaneLabel = value.focused != 0 ? .focused : .unfocused

        case 0x17:
            let (value, end) = try GeneratedProtocol.decodeGuiAgentChatModelPill(data, csStart, csStart + csLen)
            guard end == csStart + csLen else { throw ProtocolDecodeError.malformed }
            chatModelPill = value.label

        case 0x18:
            let (value, end) = try GeneratedProtocol.decodeGuiAgentChatPaneTarget(data, csStart, csStart + csLen)
            guard end == csStart + csLen else { throw ProtocolDecodeError.malformed }
            chatPaneTarget = value.windowID > 0 ? AgentPaneTarget(windowID: value.windowID, generation: value.generation) : nil

        case 0x19:
            let (value, end) = try GeneratedProtocol.decodeGuiAgentChatReplyChrome(data, csStart, csStart + csLen)
            guard end == csStart + csLen else { throw ProtocolDecodeError.malformed }
            replyChrome = AgentChatReplyChrome(
                sessionStartedAtUnixMs: value.sessionStartedAtUnixMs == 0 ? nil : value.sessionStartedAtUnixMs,
                reviewKey: value.reviewKey.isEmpty ? nil : value.reviewKey
            )

        case 0x1A:
            let (value, end) = try GeneratedProtocol.decodeGuiAgentChatStopKeyHint(data, csStart, csStart + csLen)
            guard end == csStart + csLen else { throw ProtocolDecodeError.malformed }
            stopKeyHint = value.key.isEmpty ? nil : value.key

        default: break
        }

        chatPos = csStart + csLen
    }

    if let target = stopTarget, let stopKeyHint {
        stopTarget = .init(sessionID: target.sessionID, requestID: target.requestID, keyHint: stopKeyHint)
    }

    return (.guiAgentChat(visible: chatVisible, status: AgentStatus(rawValue: chatStatus), model: chatModel, thinkingLevel: chatThinkingLevel, prompt: chatPrompt, promptLineCount: promptLineCount, promptCursorLine: promptCursorLine, promptCursorCol: promptCursorCol, promptMode: EditorMode(rawValue: promptVimMode), promptVisibleRows: promptVisibleRows, promptCompletion: promptCompletion, pendingToolName: pendingToolName, pendingToolSummary: pendingToolSummary, draftAttachmentCount: draftAttachmentCount, draftAttachmentOffer: draftAttachmentOffer, question: question, stopTarget: stopTarget, promptPresentation: promptPresentation ?? 0, queueTarget: queueTarget, lifecycle: lifecycle, composerHints: composerHints, continueTarget: continueTarget, promptFocused: promptFocused, title: chatTitle, contextUsage: chatContextUsage, pendingModelChange: chatPendingModelChange, thinkingOptions: chatThinkingOptions, paneLabel: chatPaneLabel, modelPill: chatModelPill, paneTarget: chatPaneTarget, replyChrome: replyChrome), chatPos - offset)
}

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

func decodeGUIAgentHelpCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    guard rest + 4 <= data.endIndex else { throw ProtocolDecodeError.malformed }
    let payloadLength = Int(try readU32(data, rest))
    var helpPos = rest + 4
    let helpEnd = helpPos + payloadLength
    guard helpEnd <= data.endIndex, payloadLength >= 2,
          data[helpPos] == 1, data[helpPos + 1] <= 1
    else { throw ProtocolDecodeError.malformed }
    let visible = data[helpPos + 1] == 1
    helpPos += 2
    var groups: [Wire.HelpGroup] = []
    if visible {
        guard helpPos < helpEnd else { throw ProtocolDecodeError.malformed }
        let groupCount = Int(data[helpPos])
        helpPos += 1
        try FrameDecodeAccounting.reserve(.arrayEntries, groupCount)
        groups.reserveCapacity(groupCount)
        for _ in 0..<groupCount {
            let title = try readString16(data: data, pos: &helpPos, end: helpEnd)
            guard helpPos < helpEnd else { throw ProtocolDecodeError.malformed }
            let bindingCount = Int(data[helpPos])
            helpPos += 1
            try FrameDecodeAccounting.reserve(.arrayEntries, bindingCount)
            var bindings: [(key: String, description: String)] = []
            bindings.reserveCapacity(bindingCount)
            for _ in 0..<bindingCount {
                let key = try readString8(data: data, pos: &helpPos, end: helpEnd)
                let description = try readString16(data: data, pos: &helpPos, end: helpEnd)
                bindings.append((key: key, description: description))
            }
            groups.append(.init(title: title, bindings: bindings))
        }
    }
    guard helpPos == helpEnd else { throw ProtocolDecodeError.malformed }
    return (.guiAgentHelp(visible: visible, groups: groups), 5 + payloadLength)
}

func decodeGUISurfaceLayoutCommand(data: Data, offset: Int, rest: Int) throws -> (RenderCommand?, Int) {
    guard data.count > rest else { throw ProtocolDecodeError.malformed }
    var position = rest + 1
    var conversation: GUICellRect?
    // The shared surface registry assigns 4 to the conversation content.
    let conversationSurface: UInt16 = 4
    for _ in 0..<Int(data[rest]) {
        guard data.count - position >= 3 else { throw ProtocolDecodeError.malformed }
        let section = data[position]
        let start = position + 3
        let end = start + Int(try readU16(data, position + 1))
        guard end <= data.endIndex else { throw ProtocolDecodeError.malformed }
        if section == 1 {
            let (placements, next) = try GeneratedProtocol.decodeGuiSurfaceLayoutPlacements(data, start, end)
            guard next == end else { throw ProtocolDecodeError.malformed }
            if let rect = placements.last(where: { $0.surfaceID == conversationSurface })?.rect {
                conversation = .init(row: rect.row, col: rect.col, width: rect.width, height: rect.height)
            }
        }
        position = end
    }
    return (.guiConversationRect(conversation), position - offset)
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

func decodeGUIAgentQueueCommand(data: Data, rest: Int) throws -> (RenderCommand?, Int) {
    var header = try ByteCursor(data, range: rest..<data.endIndex)
    let payloadLength = Int(try header.readUInt32())
    var payload = try header.readSubcursor(count: payloadLength)
    let end = rest + 4 + payloadLength
    switch try payload.readUInt8() {
    case 0:
        guard payload.isAtEnd else { throw ProtocolDecodeError.malformed }
        return (.guiAgentQueue(nil), 5 + payloadLength)
    case 1:
        break
    default:
        throw ProtocolDecodeError.malformed
    }

    let focused = try payload.readUInt8()
    guard focused <= 1 else { throw ProtocolDecodeError.malformed }
    let workspaceID = try payload.readUInt32()
    let recordID = try payload.readString(count: Int(try payload.readUInt16()))
    let title = try payload.readString(count: Int(try payload.readUInt16()))
    let summary = try payload.readString(count: Int(try payload.readUInt16()))
    let removedNote = try payload.readString(count: Int(try payload.readUInt16()))
    let selectedID = try payload.readUInt64()
    let hintCount = Int(try payload.readUInt8())
    try FrameDecodeAccounting.reserve(.arrayEntries, hintCount)
    var hints: [Wire.AgentQueue.Hint] = []
    hints.reserveCapacity(hintCount)
    for _ in 0..<hintCount {
        guard let action = Wire.AgentQueue.Action(rawValue: try payload.readUInt8()) else {
            throw ProtocolDecodeError.malformed
        }
        let key = try payload.readString(count: Int(try payload.readUInt8()))
        let label = try payload.readString(count: Int(try payload.readUInt16()))
        hints.append(.init(action: action, key: key, label: label))
    }
    let pending = try decodeAgentQueueRows(&payload)
    let removed = try decodeAgentQueueRows(&payload)
    let decodedEmpty: GeneratedProtocol.EmptyList
    do {
        let (empty, emptyEnd) = try GeneratedProtocol.decodeEmptyList(data, payload.offset, end)
        guard emptyEnd == end else { throw ProtocolDecodeError.malformed }
        decodedEmpty = empty
    } catch is GeneratedProtocol.DecodeError {
        throw ProtocolDecodeError.malformed
    }
    let empty: Wire.EmptyList? = decodedEmpty.title.isEmpty ? nil : .init(
        glyph: decodedEmpty.glyph, title: decodedEmpty.title, why: decodedEmpty.why,
        selected: decodedEmpty.selected,
        actions: decodedEmpty.actions.map { .init(id: $0.id, key: $0.key, label: $0.label) }
    )
    return (.guiAgentQueue(.init(
        focused: focused == 1, origin: .init(workspaceID: workspaceID, recordID: recordID),
        title: title, summary: summary, removedNote: removedNote,
        selectedID: selectedID == 0 ? nil : selectedID, hints: hints, pending: pending,
        removed: removed, empty: empty
    )), 5 + payloadLength)
}

private func decodeAgentQueueRows(_ cursor: inout ByteCursor) throws -> [Wire.AgentQueue.Row] {
    let count = Int(try cursor.readUInt8())
    try FrameDecodeAccounting.reserve(.arrayEntries, count)
    var rows: [Wire.AgentQueue.Row] = []
    rows.reserveCapacity(count)
    for _ in 0..<count {
        let identity = try Wire.AgentQueue.RowIdentity(id: cursor.readUInt64(), revision: cursor.readUInt64())
        guard identity.isValid, let kind = Wire.AgentQueue.Row.Kind(rawValue: try cursor.readUInt8()) else {
            throw ProtocolDecodeError.malformed
        }
        let label = try cursor.readString(count: Int(try cursor.readUInt8()))
        let preview = try cursor.readString(count: Int(try cursor.readUInt16()))
        let attachmentCount = try cursor.readUInt16()
        let moreLines = try cursor.readUInt16()
        let sendNow = try cursor.readUInt8()
        guard sendNow <= 1 else { throw ProtocolDecodeError.malformed }
        let labelCount = Int(try cursor.readUInt8())
        try FrameDecodeAccounting.reserve(.arrayEntries, labelCount)
        var attachments: [String] = []
        attachments.reserveCapacity(labelCount)
        for _ in 0..<labelCount {
            attachments.append(try cursor.readString(count: Int(try cursor.readUInt16())))
        }
        rows.append(.init(
            identity: identity, kind: kind, label: label, preview: preview, attachmentCount: attachmentCount,
            moreLines: moreLines, sendNow: sendNow == 1, attachments: attachments
        ))
    }
    return rows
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
