/// The agent transcripts the shared Rust core committed, presented through `AgentChatState` without copying them into Swift.

import MingaProtocol
import MingaRustCore
import MingaUI

/// One message of a committed transcript as the shell draws it: the entry, and the local time and reply footer the details companion (0xB9) gave it.
struct CoreTranscriptEntry: Sendable {
    let message: ChatMessageEntry
    let presentation: Wire.AgentTurnPresentation?
}

/// The entries the shell built for one committed transcript, in order: an immutable list of fixed-size chunks, so the next transcript shares every chunk it keeps and a frame that appends to a long transcript copies one chunk and the chunk list, never the messages it keeps.
///
/// Every chunk but the last holds exactly `chunkSize` entries; `start` is where the list begins inside the first chunk.
package struct CoreTranscriptEntries<Element: Sendable>: Sendable {
    private final class Chunk: Sendable {
        let entries: [Element]
        init(_ entries: [Element]) { self.entries = entries }
    }

    package static var chunkSize: Int { 64 }

    private var chunks: [Chunk] = []
    private var start = 0
    package private(set) var count = 0

    package init() {}

    package subscript(index: Int) -> Element {
        precondition(index >= 0 && index < count, "transcript index out of bounds")
        let position = start + index
        return chunks[position / Self.chunkSize].entries[position % Self.chunkSize]
    }

    /// The entries `trimFront ..< trimFront + kept`, sharing every whole chunk they keep.
    package func slice(trimFront: Int, kept: Int) -> CoreTranscriptEntries {
        precondition(trimFront >= 0 && kept >= 0 && trimFront + kept <= count, "slice out of bounds")
        guard kept > 0 else { return CoreTranscriptEntries() }
        var out = self
        let first = start + trimFront
        let end = first + kept
        let lastChunk = (end - 1) / Self.chunkSize
        out.chunks.removeLast(out.chunks.count - lastChunk - 1)
        let tail = end - lastChunk * Self.chunkSize
        if out.chunks[lastChunk].entries.count > tail {
            out.chunks[lastChunk] = Chunk(Array(out.chunks[lastChunk].entries.prefix(tail)))
        }
        out.chunks.removeFirst(first / Self.chunkSize)
        out.start = first % Self.chunkSize
        out.count = kept
        return out
    }

    /// Adds `added` at the end, refilling the last chunk and adding whole chunks after it.
    package mutating func append(_ added: [Element]) {
        guard !added.isEmpty else { return }
        var rest = added[...]
        if let last = chunks.last, last.entries.count < Self.chunkSize {
            let fill = rest.prefix(Self.chunkSize - last.entries.count)
            chunks[chunks.count - 1] = Chunk(last.entries + fill)
            rest = rest.dropFirst(fill.count)
        }
        while !rest.isEmpty {
            let next = rest.prefix(Self.chunkSize)
            chunks.append(Chunk(Array(next)))
            rest = rest.dropFirst(next.count)
        }
        count += added.count
    }
}

/// One committed transcript (the main one or the subagent peek's child) as the shell presents it: an immutable, `Sendable` value prepared from the core's conversation snapshot and the previous projection alone, so it can be prepared on any thread.
///
/// It keeps the conversation it was read from alive, so the next preparation's comparison by message identity can never match a freed address.
struct CoreTranscriptProjection: Sendable {
    let selector: MingaTranscriptSelector
    /// The conversation this transcript was read from; nil before the first one on a connection.
    let conversation: MingaConversationSnapshot?
    let entries: CoreTranscriptEntries<CoreTranscriptEntry>
    let epoch: UInt32
    let truncated: Bool
    /// Entries this preparation built from the core.
    let built: Int

    /// The projection before any frame on a connection.
    nonisolated static func initial(_ selector: MingaTranscriptSelector) -> CoreTranscriptProjection {
        CoreTranscriptProjection(
            selector: selector, conversation: nil, entries: CoreTranscriptEntries(), epoch: 0, truncated: false,
            built: 0
        )
    }

    /// The projection of `conversation`'s transcript, or nil when no frame changed it since `previous`. It reuses the entries of every message `previous` shares with it, by the core's message identity, and builds the rest from the core.
    nonisolated static func prepare(_ conversation: MingaConversationSnapshot, after previous: CoreTranscriptProjection) -> CoreTranscriptProjection? {
        let selector = previous.selector
        guard !conversation.hasSameTranscript(selector, as: previous.conversation) else { return nil }
        let after = conversation.transcript(selector)
        let overlap = conversation.transcriptOverlap(selector, with: previous.conversation)
        let count = after?.messageCount ?? 0
        var entries = previous.entries.slice(trimFront: overlap.trimFront, kept: overlap.kept)
        let built = (overlap.kept..<max(count, overlap.kept)).map { index in
            let message = conversation.message(selector, at: index)
            return CoreTranscriptEntry(
                message: ChatMessageEntry(message, index: index),
                presentation: message.flatMap { Wire.AgentTurnPresentation($0.details) }
            )
        }
        entries.append(built)
        return CoreTranscriptProjection(
            selector: selector, conversation: conversation, entries: entries, epoch: after?.epoch ?? 0,
            truncated: after?.truncated ?? false, built: built.count
        )
    }
}

/// A committed transcript as `AgentChatState` reads it: the projection's entries, by index, with no read from the core.
@MainActor
final class CoreAgentTranscript: AgentTranscriptSource {
    private let entries: CoreTranscriptEntries<CoreTranscriptEntry>

    init(_ projection: CoreTranscriptProjection) {
        entries = projection.entries
    }

    var count: Int { entries.count }
    func entry(at index: Int) -> ChatMessageEntry { entries[index].message }
    func entryID(at index: Int) -> Int { entries[index].message.id }
    func presentation(at index: Int) -> Wire.AgentTurnPresentation? { entries[index].presentation }
}

extension Wire.AgentTurnPresentation {
    /// The local time and reply footer `details` gave a message, or nil when it gave neither. The footer kind is held as the BEAM sent it: 1 draws the waiting strip and 2 the changed-files strip, each with its label and duration as sent, and any other kind draws no footer, so a footer this shell cannot read never refuses the frame.
    nonisolated init?(_ details: MingaTranscriptDetails?) {
        guard let details else { return nil }
        let footer: Wire.AgentReplyFooter? = switch details.footerKind {
        case 1: .waiting(label: details.footerLabel)
        case 2: .changed(label: details.footerLabel, duration: details.footerDuration)
        default: nil
        }
        let timestamp = details.timestamp.isEmpty ? nil : details.timestamp
        guard timestamp != nil || footer != nil else { return nil }
        self.init(timestamp: timestamp, footer: footer)
    }
}

/// Publishes one transcript of the core's committed conversation onto an `AgentChatState`. The projection is a pure function of the conversation and the previous projection (`CoreTranscriptProjection.prepare`); this type only holds the last one and hands it to the state.
@MainActor
package final class CoreTranscriptPublisher {
    private var projection: CoreTranscriptProjection
    /// Entries built from the core since this publisher was made, for tests and the native render performance replay.
    package private(set) var entriesBuilt = 0

    init(_ selector: MingaTranscriptSelector) {
        projection = .initial(selector)
    }

    /// Publishes `conversation`'s transcript on `state` when a frame changed it since the last publication. Returns whether it published.
    @discardableResult
    func publish(_ conversation: MingaConversationSnapshot, to state: AgentChatState) -> Bool {
        guard let next = CoreTranscriptProjection.prepare(conversation, after: projection) else { return false }
        projection = next
        entriesBuilt += next.built
        state.publishTranscript(
            AgentTranscriptMessages(source: CoreAgentTranscript(next)),
            epoch: next.epoch, truncated: next.truncated
        )
        return true
    }

    /// Forgets the published conversation: a new connection's first frame starts from a fresh session.
    func replaceConnection() {
        projection = .initial(projection.selector)
    }
}

extension ChatMessageEntry {
    /// The entry the shell draws for a message the core holds. A missing message or a body type this shell does not know draws as an empty system line, never a crash.
    init(_ message: MingaTranscriptMessage?, index: Int) {
        guard let message else {
            self = .system(id: -1 - index, text: "", isError: false)
            return
        }
        let id = Int(message.id)
        let details = message.details
        let diffCounts = details?.diffCounts.map { Wire.LineDiffCounts(added: $0.added, removed: $0.removed) }
        switch message.body {
        case .user(let text):
            self = .user(id: id, text: text)
        case .sentNow(let text):
            self = .sentNow(id: id, text: text)
        case .assistant(let text):
            self = .assistant(id: id, text: text)
        case .thinking(let text, let collapsed, let durationMs):
            self = .thinking(id: id, text: text, collapsed: collapsed, durationMs: durationMs)
        case .system(let text, let isError):
            self = .system(id: id, text: text, isError: isError)
        case .usage(let usage):
            self = .usage(
                id: id, input: usage.input, output: usage.output, cacheRead: usage.cacheRead,
                cacheWrite: usage.cacheWrite, costMicros: usage.costMicros
            )
        case .styledAssistant(let lines):
            self = .styledAssistant(id: id, lines: lines.map(Wire.StyledTextRun.line))
        case .markdown(let blocks):
            self = .assistantMarkdown(id: id, blocks: blocks.compactMap(Wire.AgentMarkdownBlock.init))
        case .toolCall(let call):
            let step = Wire.ToolStep(
                text: call.step, state: call.state,
                folderRecovery: call.folderRecovery.map {
                    Wire.FolderRecoveryOffer(high: $0.offer.high, low: $0.offer.low, label: $0.label, keyHint: $0.keyHint)
                },
                diffCounts: diffCounts, startedAtUnixMs: details?.startedAtUnixMs,
                stopKey: details.flatMap { $0.stopKey.isEmpty ? nil : $0.stopKey }
            )
            let retained = call.retainedOutput.map { Wire.RetainedOutputOffer(high: $0.high, low: $0.low) }
            let source = call.source.map { Wire.TranscriptSourceOffer(high: $0.offer.high, low: $0.offer.low, label: $0.label) }
            if call.styled {
                self = .styledToolCall(
                    id: id, name: call.name, summary: call.summary, status: call.status, isError: call.isError,
                    collapsed: call.collapsed, autoApprovedScope: call.autoApproved, durationMs: call.durationMs,
                    resultLines: call.resultLines.map(Wire.StyledTextRun.line), previewKind: call.previewKind,
                    previewLines: call.previewLines, retainedOutputOffer: retained, sourceOffer: source, step: step
                )
            } else {
                self = .toolCall(
                    id: id, name: call.name, summary: call.summary, status: call.status, isError: call.isError,
                    collapsed: call.collapsed, autoApprovedScope: call.autoApproved, durationMs: call.durationMs,
                    result: call.result, previewKind: call.previewKind, previewLines: call.previewLines,
                    retainedOutputOffer: retained, sourceOffer: source, step: step
                )
            }
        case .approval(let card):
            let offer = Wire.ApprovalOffer(
                accessLines: card.accessLines, ruleText: card.ruleText,
                actions: card.actions.compactMap { action in
                    AgentApprovalDecision(wire: action.decision).map {
                        Wire.ApprovalAction(key: action.key, decision: $0, label: action.label)
                    }
                },
                keyHint: card.keyHintKeys.isEmpty ? nil : AgentComposerHint(keys: card.keyHintKeys, action: card.keyHintAction),
                filename: details.flatMap { $0.editFilename.isEmpty ? nil : $0.editFilename },
                diffCounts: diffCounts
            )
            self = .approvalToolCall(
                id: id, name: card.name, summary: card.summary, toolCallId: card.toolCallID, sessionId: card.sessionID,
                requestId: card.requestID, previewKind: card.previewKind, previewLines: card.previewLines, offer: offer
            )
        case .unknown:
            self = .system(id: id, text: "", isError: false)
        }
    }
}

private extension AgentApprovalDecision {
    /// The decision an `agent_approval_decision` byte names, or nil for 0 and bytes a newer core adds; the card then offers no control for it.
    init?(wire byte: UInt8) {
        switch GeneratedProtocol.AgentApprovalDecision(rawValue: byte) {
        case .approve: self = .approve
        case .approveSession: self = .approveSession
        case .approveTurn: self = .approveTurn
        case .reject: self = .reject
        case .approveRuleSession: self = .approveRuleSession
        case .approveRuleProject: self = .approveRuleProject
        default: return nil
        }
    }
}

private extension Wire.StyledTextRun {
    init(_ run: MingaTranscriptRun) {
        self.init(
            text: run.text,
            fgR: UInt8(truncatingIfNeeded: run.fg >> 16), fgG: UInt8(truncatingIfNeeded: run.fg >> 8), fgB: UInt8(truncatingIfNeeded: run.fg),
            bgR: UInt8(truncatingIfNeeded: run.bg >> 16), bgG: UInt8(truncatingIfNeeded: run.bg >> 8), bgB: UInt8(truncatingIfNeeded: run.bg),
            bold: run.flags & 0x01 != 0, italic: run.flags & 0x02 != 0, underline: run.flags & 0x04 != 0,
            code: run.flags & 0x10 != 0, linkURL: run.url
        )
    }

    static func line(_ runs: [MingaTranscriptRun]) -> [Wire.StyledTextRun] {
        runs.map(Wire.StyledTextRun.init)
    }
}

private extension Wire.AgentMarkdownBlock {
    /// The block the core holds. A kind byte this shell does not know is left out. A spacer's height is as sent; every other kind keeps height 1, as the protocol reads it.
    init?(_ block: MingaMarkdownBlock) {
        guard let kind = Wire.AgentMarkdownBlockKind(rawValue: block.kind) else { return nil }
        self.init(
            id: block.id, kind: kind, flags: block.flags, lines: block.lines.map(Wire.StyledTextRun.line),
            level: block.level, indent: block.indent, ordered: block.ordered, ordinal: block.ordinal,
            height: kind == .spacer ? block.height : 1, language: block.language, label: block.label,
            targetPath: block.targetPath, capabilityFlags: block.capabilityFlags
        )
    }
}

extension Wire.SubagentPeek {
    /// The peek `chrome` holds, or the empty peek when no frame sent one.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> Wire.SubagentPeek {
        Wire.SubagentPeek(chrome.subagentPeek)
    }

    /// The peek the core committed, drawn as the core holds it. The core is the authority on which peeks a frame may carry (`rust/reference/README.md`, "The subagent peek"), so this draws its pane without checking it again.
    init(_ peek: MingaSubagentPeek?) {
        guard let peek else { self = .empty; return }
        let steps = peek.steps.map { Step(entryID: $0.entryID, token: $0.token, label: $0.label, report: $0.report) }
        let pane = peek.pane.map { fields in
            func rect(_ r: MingaCellRect) -> Rect { Rect(row: r.row, col: r.col, width: r.width, height: r.height) }
            return Pane(
                windowID: fields.windowID, parentRect: rect(fields.parentRect), peekRect: rect(fields.peekRect),
                token: fields.token, parent: fields.parent, title: fields.title, state: fields.state,
                elapsed: fields.elapsed, index: fields.index,
                siblings: fields.siblings.map { Sibling(token: $0.token, title: $0.title, state: $0.state) },
                brief: fields.brief, result: fields.result, prompt: fields.prompt,
                cursorRow: fields.cursorRow, cursorColumn: fields.cursorColumn, flags: fields.flags, notice: fields.notice,
                promptIsLossy: fields.promptIsLossy
            )
        }
        self.init(parentWindowID: peek.parentWindowID, steps: steps, pane: pane)
    }
}
