import Foundation
import MingaProtocol
import MingaUI

/// Test-only encoder for the agent transcript commands the BEAM sends (`docs/GUI_PROTOCOL.md`: `gui_agent_transcript` 0x86, `gui_subagent_peek` 0xAF, `gui_subagent_peek_transcript` 0xB0), so a test or benchmark can drive the shared Rust core with transcripts it states as the entries the shell draws.
///
/// Each message is written from a `ChatMessageEntry` with the body type the entry names: an entry with a retained output, source or folder recovery offer takes the body type that carries it, and an approval card's status is 0.
@MainActor
enum TranscriptWire {
    /// One transcript update: a full replace (`trimFront` and `baseCount` ignored) or an append.
    enum Update {
        case fullReplace
        case append(trimFront: UInt32, baseCount: UInt32)
    }

    /// `gui_agent_transcript` carrying `messages`.
    static func agentTranscript(
        _ update: Update, epoch: UInt32, truncated: Bool = false, _ messages: [ChatMessageEntry],
        presentations: [Int: RawPresentation] = [:]
    ) -> Data {
        command(OP_GUI_AGENT_TRANSCRIPT, update, epoch: epoch, truncated: truncated, messages, presentations: presentations)
    }

    /// `gui_subagent_peek_transcript` carrying `messages`.
    static func peekTranscript(_ update: Update, epoch: UInt32, truncated: Bool = false, _ messages: [ChatMessageEntry]) -> Data {
        command(OP_GUI_SUBAGENT_PEEK_TRANSCRIPT, update, epoch: epoch, truncated: truncated, messages)
    }

    /// `gui_subagent_peek` carrying `peek`'s parent window, steps and pane.
    static func subagentPeek(_ peek: Wire.SubagentPeek) -> Data {
        var body = Data()
        appendU16(peek.parentWindowID, to: &body)
        appendU16(UInt16(peek.steps.count), to: &body)
        for step in peek.steps {
            appendU32(step.entryID, to: &body)
            appendString16(step.token, to: &body)
            appendString16(step.label, to: &body)
            appendString16(step.report, to: &body)
        }
        if let pane = peek.pane {
            body.append(1)
            appendU16(pane.windowID, to: &body)
            for rect in [pane.parentRect, pane.peekRect] {
                for value in [rect.row, rect.col, rect.width, rect.height] { appendU16(value, to: &body) }
            }
            appendString16(pane.token, to: &body)
            appendString16(pane.parent, to: &body)
            appendString16(pane.title, to: &body)
            body.append(pane.state)
            appendString8(pane.elapsed, to: &body)
            appendU16(pane.index, to: &body)
            appendU16(UInt16(pane.siblings.count), to: &body)
            for sibling in pane.siblings {
                appendString16(sibling.token, to: &body)
                appendString16(sibling.title, to: &body)
                body.append(sibling.state)
            }
            appendString32(pane.brief, to: &body)
            appendString32(pane.result, to: &body)
            appendString32(pane.prompt, to: &body)
            appendU32(pane.cursorRow, to: &body)
            appendU32(pane.cursorColumn, to: &body)
            body.append(pane.flags)
            appendString16(pane.notice, to: &body)
        } else {
            body.append(0)
        }
        return length32(OP_GUI_SUBAGENT_PEEK, body)
    }

    /// One whole frame holding `content`: a keyframe (`base` 0) opens with the complete theme `themeSlots` names, which the core requires of a keyframe.
    static func frame(frameSeq: UInt32, base: UInt32, themeSlots: [UInt8], _ content: Data) -> Data {
        var out = Data([OP_BEGIN_FRAME])
        appendU32(frameSeq, to: &out)
        appendU32(base, to: &out)
        appendU32(1, to: &out)
        if base == 0 {
            out.append(contentsOf: [OP_GUI_THEME, UInt8(themeSlots.count)])
            for slot in themeSlots { out.append(contentsOf: [slot, slot, slot, slot]) }
        }
        out.append(content)
        out.append(OP_COMMIT_FRAME)
        appendU32(frameSeq, to: &out)
        appendU32(0, to: &out)
        return out
    }

    /// A message's local time and reply footer as the details companion sends them: the timestamp, the footer kind as sent (0 none, 1 waiting, 2 changed) and its label and duration, each as raw bytes so a test can send text that is not UTF-8.
    struct RawPresentation {
        var timestamp: [UInt8] = []
        var footerKind: UInt8 = 0
        var footerLabel: [UInt8] = []
        var footerDuration: [UInt8] = []
        var occurredAtUnixMs: UInt64 = 0

        init(timestamp: String = "", footerKind: UInt8 = 0, footerLabel: String = "", footerDuration: String = "", occurredAtUnixMs: UInt64 = 0) {
            self.init(raw: Array(timestamp.utf8), footerKind: footerKind, footerLabel: Array(footerLabel.utf8), footerDuration: Array(footerDuration.utf8), occurredAtUnixMs: occurredAtUnixMs)
        }

        init(raw timestamp: [UInt8], footerKind: UInt8, footerLabel: [UInt8], footerDuration: [UInt8], occurredAtUnixMs: UInt64 = 0) {
            self.timestamp = timestamp
            self.footerKind = footerKind
            self.footerLabel = footerLabel
            self.footerDuration = footerDuration
            self.occurredAtUnixMs = occurredAtUnixMs
        }

        var isEmpty: Bool { timestamp.isEmpty && footerKind == 0 && footerLabel.isEmpty && footerDuration.isEmpty && occurredAtUnixMs == 0 }
    }

    private static func command(
        _ opcode: UInt8, _ update: Update, epoch: UInt32, truncated: Bool, _ messages: [ChatMessageEntry],
        presentations: [Int: RawPresentation] = [:]
    ) -> Data {
        var body = Data([1])
        body.reserveCapacity(messages.count * 64)
        switch update {
        case .fullReplace:
            body.append(0)
            appendU32(epoch, to: &body)
            body.append(truncated ? 1 : 0)
        case .append(let trimFront, let baseCount):
            body.append(1)
            appendU32(epoch, to: &body)
            body.append(truncated ? 1 : 0)
            appendU32(trimFront, to: &body)
            appendU32(baseCount, to: &body)
        }
        appendU32(UInt32(messages.count), to: &body)
        for message in messages {
            let encoded = self.body(message)
            appendU32(UInt32(truncatingIfNeeded: message.id), to: &body)
            appendU32(UInt32(encoded.count), to: &body)
            body.append(encoded)
        }
        return details(epoch: epoch, messages, presentations: presentations) + length32(opcode, body)
    }

    /// The `gui_agent_transcript_details` (0xB9) companion the BEAM sends before an update whose tool calls or approvals carry line counts, a start time, a Stop key or an edit filename, or whose messages carry a local time or reply footer in `presentations` (by message id), or nothing when none does.
    static func details(epoch: UInt32, _ messages: [ChatMessageEntry], presentations: [Int: RawPresentation] = [:]) -> Data {
        var records = Data()
        var count: UInt32 = 0
        for message in messages {
            let diff: Wire.LineDiffCounts?
            var filename = ""
            var startedAt: UInt64 = 0
            var stopKey = ""
            let presentation = presentations[message.id] ?? RawPresentation()
            switch message {
            case .toolCall(_, _, _, _, _, _, _, _, _, _, _, _, _, let step), .styledToolCall(_, _, _, _, _, _, _, _, _, _, _, _, _, let step):
                diff = step.diffCounts
                startedAt = step.startedAtUnixMs ?? 0
                stopKey = step.stopKey ?? ""
            case .approvalToolCall(_, _, _, _, _, _, _, _, let offer):
                diff = offer.diffCounts
                filename = offer.filename ?? ""
            default:
                diff = nil
            }
            guard diff != nil || !filename.isEmpty || startedAt != 0 || !stopKey.isEmpty || !presentation.isEmpty else { continue }
            count += 1
            appendU32(UInt32(truncatingIfNeeded: message.id), to: &records)
            records.append(diff == nil ? 0 : 1)
            appendU32(diff?.added ?? 0, to: &records)
            appendU32(diff?.removed ?? 0, to: &records)
            appendString16(filename, to: &records)
            withUnsafeBytes(of: startedAt.bigEndian) { records.append(contentsOf: $0) }
            appendString16(stopKey, to: &records)
            appendBytes16(presentation.timestamp, to: &records)
            records.append(presentation.footerKind)
            appendBytes16(presentation.footerLabel, to: &records)
            appendBytes16(presentation.footerDuration, to: &records)
            withUnsafeBytes(of: presentation.occurredAtUnixMs.bigEndian) { records.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(0).bigEndian) { records.append(contentsOf: $0) }
        }
        guard count > 0 else { return Data() }
        var payload = Data()
        appendU32(epoch, to: &payload)
        appendU32(count, to: &payload)
        payload.append(records)
        return length32(OP_GUI_AGENT_TRANSCRIPT_DETAILS, payload)
    }

    /// The message body codec's bytes for `entry`.
    static func body(_ entry: ChatMessageEntry) -> Data {
        var out = Data()
        switch entry {
        case .user(_, let text):
            out.append(0x01)
            appendString32(text, to: &out)
        case .sentNow(_, let text):
            out.append(0x10)
            appendString32(text, to: &out)
        case .assistant(_, let text):
            out.append(0x02)
            appendString32(text, to: &out)
        case .thinking(_, let text, let collapsed, let durationMs):
            out.append(0x03)
            out.append(collapsed ? 1 : 0)
            appendString32(text, to: &out)
            appendU32(durationMs, to: &out)
        case .system(_, let text, let isError):
            out.append(0x05)
            out.append(isError ? 1 : 0)
            appendString32(text, to: &out)
        case .usage(_, let input, let output, let cacheRead, let cacheWrite, let costMicros):
            out.append(0x06)
            for value in [input, output, cacheRead, cacheWrite, costMicros] { appendU32(value, to: &out) }
        case .styledAssistant(_, let lines):
            out.append(0x07)
            appendStyledLines(lines, to: &out)
        case .assistantMarkdown(_, let blocks):
            out.append(0x0A)
            appendU16(UInt16(blocks.count), to: &out)
            for block in blocks { appendBlock(block, to: &out) }
        case .toolCall(_, let name, let summary, let status, let isError, let collapsed, let autoApproved, let durationMs, let result, let previewKind, let previewLines, let retained, let source, let step):
            out.append(toolCallPrefix(plain: true, retained: retained, source: source, step: step))
            appendToolCallHead(status: status, isError: isError, collapsed: collapsed, durationMs: durationMs, name: name, summary: summary, step: step, to: &out)
            appendString32(result, to: &out)
            out.append(autoApproved)
            appendPreview(kind: previewKind, lines: previewLines, to: &out)
        case .styledToolCall(_, let name, let summary, let status, let isError, let collapsed, let autoApproved, let durationMs, let resultLines, let previewKind, let previewLines, let retained, let source, let step):
            out.append(toolCallPrefix(plain: false, retained: retained, source: source, step: step))
            appendToolCallHead(status: status, isError: isError, collapsed: collapsed, durationMs: durationMs, name: name, summary: summary, step: step, to: &out)
            appendStyledLines(resultLines, to: &out)
            out.append(autoApproved)
            appendPreview(kind: previewKind, lines: previewLines, to: &out)
        case .approvalToolCall(_, let name, let summary, let toolCallId, let sessionId, let requestId, let previewKind, let previewLines, let offer):
            out.append(0x09)
            out.append(0)
            for text in [name, summary, toolCallId, sessionId, requestId] { appendString16(text, to: &out) }
            appendPreview(kind: previewKind, lines: previewLines, to: &out)
            appendU16(UInt16(offer.accessLines.count), to: &out)
            for line in offer.accessLines { appendString16(line, to: &out) }
            appendString16(offer.ruleText, to: &out)
            out.append(UInt8(offer.actions.count))
            for action in offer.actions {
                appendString8(action.key, to: &out)
                out.append(decisionByte(action.decision))
                appendString16(action.label, to: &out)
            }
            appendString16(offer.keyHint?.keys ?? "", to: &out)
            appendString16(offer.keyHint?.action ?? "", to: &out)
        }
        return out
    }

    /// The type byte and the offers that precede a tool call's fields: 0x04/0x08 plain, 0x0B/0x0C with retained output, 0x0D with folder recovery, 0x0E/0x0F with a source.
    private static func toolCallPrefix(plain: Bool, retained: Wire.RetainedOutputOffer?, source: Wire.TranscriptSourceOffer?, step: Wire.ToolStep) -> Data {
        var out = Data()
        if let source {
            out.append(plain ? 0x0E : 0x0F)
            appendOffer(source.high, source.low, to: &out)
            appendString16(source.label, to: &out)
            if let retained {
                out.append(1)
                appendOffer(retained.high, retained.low, to: &out)
            } else {
                out.append(0)
            }
        } else if let recovery = step.folderRecovery, plain {
            out.append(0x0D)
            appendOffer(recovery.high, recovery.low, to: &out)
            appendString16(recovery.label, to: &out)
            appendString16(recovery.keyHint, to: &out)
        } else if let retained {
            out.append(plain ? 0x0B : 0x0C)
            appendOffer(retained.high, retained.low, to: &out)
        } else {
            out.append(plain ? 0x04 : 0x08)
        }
        return out
    }

    private static func appendToolCallHead(status: UInt8, isError: Bool, collapsed: Bool, durationMs: UInt32, name: String, summary: String, step: Wire.ToolStep, to out: inout Data) {
        out.append(status)
        out.append(isError ? 1 : 0)
        out.append(collapsed ? 1 : 0)
        appendU32(durationMs, to: &out)
        appendString16(name, to: &out)
        appendString16(summary, to: &out)
        out.append(step.state)
        appendString16(step.text, to: &out)
    }

    private static func appendPreview(kind: UInt8, lines: [String], to out: inout Data) {
        out.append(kind)
        appendU16(UInt16(lines.count), to: &out)
        for line in lines { appendString16(line, to: &out) }
    }

    private static func appendStyledLine(_ line: [Wire.StyledTextRun], to out: inout Data) {
        appendU16(UInt16(line.count), to: &out)
        for run in line {
            appendString16(run.text, to: &out)
            out.append(contentsOf: [run.fgR, run.fgG, run.fgB, run.bgR, run.bgG, run.bgB])
            var flags: UInt8 = 0
            if run.bold { flags |= 0x01 }
            if run.italic { flags |= 0x02 }
            if run.underline { flags |= 0x04 }
            if run.linkURL != nil { flags |= 0x08 }
            if run.code { flags |= 0x10 }
            out.append(flags)
            if let url = run.linkURL { appendString16(url, to: &out) }
        }
    }

    private static func appendStyledLines(_ lines: [[Wire.StyledTextRun]], to out: inout Data) {
        appendU16(UInt16(lines.count), to: &out)
        for line in lines {
            appendStyledLine(line, to: &out)
        }
    }

    private static func appendBlock(_ block: Wire.AgentMarkdownBlock, to out: inout Data) {
        appendU32(block.id, to: &out)
        out.append(block.kind.rawValue)
        out.append(block.flags)
        switch block.kind {
        case .paragraph, .blockquote:
            appendStyledLines(block.lines, to: &out)
        case .heading:
            out.append(block.level)
            appendStyledLines(block.lines, to: &out)
        case .listItem:
            out.append(block.indent)
            out.append(block.ordered ? 1 : 0)
            appendU32(block.ordinal, to: &out)
            appendStyledLines(block.lines, to: &out)
        case .rule:
            break
        case .spacer:
            out.append(block.height)
        case .codeBlock:
            appendString16(block.language, to: &out)
            appendString16(block.label, to: &out)
            appendString16(block.targetPath, to: &out)
            out.append(block.capabilityFlags)
            appendStyledLines(block.lines, to: &out)
        case .table:
            out.append(UInt8(block.tableAlignments.count))
            for alignment in block.tableAlignments {
                out.append(alignment.rawValue)
            }
            for cell in block.tableHeaderCells {
                appendStyledLine(cell, to: &out)
            }
            appendU16(UInt16(block.tableRows.count), to: &out)
            for row in block.tableRows {
                for cell in row {
                    appendStyledLine(cell, to: &out)
                }
            }
        }
    }

    private static func decisionByte(_ decision: AgentApprovalDecision) -> UInt8 {
        switch decision {
        case .approve: 1
        case .approveSession: 2
        case .approveTurn: 3
        case .reject: 4
        case .approveRuleSession: 5
        case .approveRuleProject: 6
        }
    }

    private static func appendOffer(_ high: UInt64, _ low: UInt64, to out: inout Data) {
        withUnsafeBytes(of: high.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: low.bigEndian) { out.append(contentsOf: $0) }
    }

    private static func appendU16(_ value: UInt16, to out: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { out.append(contentsOf: $0) }
    }

    private static func appendU32(_ value: UInt32, to out: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { out.append(contentsOf: $0) }
    }

    private static func appendString8(_ text: String, to out: inout Data) {
        out.append(UInt8(text.utf8.count))
        out.append(contentsOf: text.utf8)
    }

    private static func appendString16(_ text: String, to out: inout Data) {
        appendU16(UInt16(text.utf8.count), to: &out)
        out.append(contentsOf: text.utf8)
    }

    private static func appendBytes16(_ bytes: [UInt8], to out: inout Data) {
        appendU16(UInt16(bytes.count), to: &out)
        out.append(contentsOf: bytes)
    }

    private static func appendString32(_ text: String, to out: inout Data) {
        appendU32(UInt32(text.utf8.count), to: &out)
        out.append(contentsOf: text.utf8)
    }

    private static func length32(_ opcode: UInt8, _ body: Data) -> Data {
        var out = Data([opcode])
        appendU32(UInt32(body.count), to: &out)
        out.append(body)
        return out
    }
}
