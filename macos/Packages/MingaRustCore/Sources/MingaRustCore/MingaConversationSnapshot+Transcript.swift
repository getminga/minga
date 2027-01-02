import CMingaMacosCore
import Foundation

/// Which transcript of a conversation snapshot to read: the main transcript (`gui_agent_transcript`, 0x86) or the open subagent peek's child transcript (`gui_subagent_peek_transcript`, 0xB0).
public enum MingaTranscriptSelector: UInt8, Sendable {
    case main = 0
    case peek = 1
}

/// A transcript's state: whether a full replace seeded it, its epoch, whether older messages sit outside the resident window, and how many messages it holds.
public struct MingaTranscriptState: Sendable, Equatable {
    public let seeded: Bool
    public let epoch: UInt32
    public let truncated: Bool
    public let messageCount: Int
}

/// A message's identity: the address of the message the core shares between every snapshot that holds it. Two snapshots give the same identity for a message exactly when they share it, and a message a later frame streamed again has a new one. An identity names a message only while a snapshot holding it is alive, so compare identities from snapshots that are both alive.
public struct MingaMessageIdentity: Hashable, Sendable {
    public let rawValue: UInt
}

/// Which run of an older snapshot's messages a newer snapshot's transcript starts with: the older snapshot's messages `trimFront ..< trimFront + kept` are the newer one's first `kept` messages, the very same ones. The newer snapshot's messages from `kept` on are ones the older snapshot did not hold at that place.
public struct MingaTranscriptOverlap: Sendable, Equatable {
    public let trimFront: Int
    public let kept: Int
}

extension MingaConversationSnapshot {
    /// The transcript `which` names, or `nil` for the peek's while no peek is open.
    public func transcript(_ which: MingaTranscriptSelector) -> MingaTranscriptState? {
        var raw = CMingaMacosCore.MingaTranscript()
        guard minga_conversation_snapshot_transcript(handle, which.rawValue, &raw) else { return nil }
        return MingaTranscriptState(seeded: raw.seeded, epoch: raw.epoch, truncated: raw.truncated, messageCount: raw.message_count)
    }

    /// The identity of message `index`, or `nil` when there is no such message.
    public func messageIdentity(_ which: MingaTranscriptSelector, at index: Int) -> MingaMessageIdentity? {
        guard index >= 0, let message = minga_conversation_snapshot_message(handle, which.rawValue, index) else { return nil }
        return MingaMessageIdentity(rawValue: UInt(bitPattern: message))
    }

    /// The identities of messages `start ..< start + count`, read in one call; shorter when the transcript ends first.
    public func messageIdentities(_ which: MingaTranscriptSelector, from start: Int, count: Int) -> [MingaMessageIdentity] {
        guard start >= 0, count > 0 else { return [] }
        var pointers = [OpaquePointer?](repeating: nil, count: count)
        let written = pointers.withUnsafeMutableBufferPointer { buffer in
            minga_conversation_snapshot_messages(handle, which.rawValue, start, buffer.baseAddress, count)
        }
        return pointers.prefix(written).compactMap { $0.map { MingaMessageIdentity(rawValue: UInt(bitPattern: $0)) } }
    }

    /// The BEAM id of message `index`, or `nil` when there is no such message. Reads no other field.
    public func messageID(_ which: MingaTranscriptSelector, at index: Int) -> UInt32? {
        guard index >= 0, let message = minga_conversation_snapshot_message(handle, which.rawValue, index) else { return nil }
        var header = CMingaMacosCore.MingaTranscriptMessageHeader()
        guard minga_transcript_message_header(message, &header) else { return nil }
        return header.id
    }

    /// Message `index`, read whole from the core, or `nil` when there is no such message.
    public func message(_ which: MingaTranscriptSelector, at index: Int) -> MingaTranscriptMessage? {
        guard index >= 0, let message = minga_conversation_snapshot_message(handle, which.rawValue, index) else { return nil }
        var raw = CMingaMacosCore.MingaTranscriptDetails()
        let details = minga_conversation_snapshot_message_details(handle, which.rawValue, index, &raw)
            ? MingaTranscriptDetails(raw) : nil
        // The pointer borrows from this snapshot, which `self` keeps alive for the whole read.
        return withExtendedLifetime(self) { MingaTranscriptMessage(message, details: details) }
    }

    /// Whether this snapshot holds the very transcript `which` names that `previous` holds, so no frame between them changed it. `nil` stands for a fresh session's conversation. A false answer may still name equal transcripts; `transcriptOverlap` says what they share. Keep `previous` alive while comparing.
    public func hasSameTranscript(_ which: MingaTranscriptSelector, as previous: MingaConversationSnapshot?) -> Bool {
        minga_conversation_snapshot_same_transcript(handle, previous?.handle, which.rawValue)
    }

    /// The run of `previous`'s messages this snapshot's transcript `which` starts with, each compared by identity. Nothing is shared with a `nil` previous, a missing transcript, or after a full replace. Keep `previous` alive while comparing.
    public func transcriptOverlap(_ which: MingaTranscriptSelector, with previous: MingaConversationSnapshot?) -> MingaTranscriptOverlap {
        var trimFront = 0
        var kept = 0
        guard minga_conversation_snapshot_transcript_overlap(handle, previous?.handle, which.rawValue, &trimFront, &kept) else {
            return MingaTranscriptOverlap(trimFront: 0, kept: 0)
        }
        return MingaTranscriptOverlap(trimFront: trimFront, kept: kept)
    }

    /// The open peek's child token as sent, or `nil` while no peek is open.
    public var peekToken: [UInt8]? {
        var raw = CMingaMacosCore.MingaBytes()
        guard minga_conversation_snapshot_peek_token(handle, &raw) else { return nil }
        guard raw.len > 0, let pointer = raw.ptr else { return [] }
        return Array(UnsafeBufferPointer(start: pointer, count: raw.len))
    }
}

/// One transcript message as the core holds it: its BEAM id and its body.
public struct MingaTranscriptMessage: Sendable, Equatable {
    public enum Body: Sendable, Equatable {
        case user(String)
        /// A message sent into a working turn, drawn inside the reply that read it (0x10).
        case sentNow(String)
        case assistant(String)
        case thinking(text: String, collapsed: Bool, durationMs: UInt32)
        /// `isError` is the level byte 1.
        case system(text: String, isError: Bool)
        case usage(MingaTranscriptUsage)
        case styledAssistant([[MingaTranscriptRun]])
        case markdown([MingaMarkdownBlock])
        case toolCall(MingaToolCall)
        case approval(MingaApprovalCard)
        /// A body type this shell does not know, from a newer core; it draws nothing.
        case unknown(kind: UInt8)
    }

    public let id: UInt32
    public let body: Body
    /// What the `gui_agent_transcript_details` (0xB9) that preceded this message's update said about it, or `nil` when it said nothing.
    public let details: MingaTranscriptDetails?

    public init(id: UInt32, body: Body, details: MingaTranscriptDetails? = nil) {
        self.id = id
        self.body = body
        self.details = details
    }

    /// Reads `message`, which must borrow from a snapshot the caller keeps alive.
    init(_ message: OpaquePointer, details: MingaTranscriptDetails?) {
        var header = CMingaMacosCore.MingaTranscriptMessageHeader()
        guard minga_transcript_message_header(message, &header) else {
            self.init(id: 0, body: .unknown(kind: 0), details: details)
            return
        }
        self.init(id: header.id, body: Self.body(message, header), details: details)
    }

    private static func body(_ message: OpaquePointer, _ header: CMingaMacosCore.MingaTranscriptMessageHeader) -> Body {
        switch header.kind {
        case 0x01, 0x02, 0x03, 0x05, 0x10:
            var raw = CMingaMacosCore.MingaTranscriptText()
            guard minga_transcript_message_text(message, &raw) else { return .unknown(kind: header.kind) }
            let text = MingaUTF8.string(raw.text)
            switch header.kind {
            case 0x01: return .user(text)
            case 0x02: return .assistant(text)
            case 0x03: return .thinking(text: text, collapsed: raw.collapsed, durationMs: raw.duration_ms)
            case 0x05: return .system(text: text, isError: raw.system_level != 0)
            default: return .sentNow(text)
            }
        case 0x06:
            var raw = CMingaMacosCore.MingaTranscriptUsage()
            guard minga_transcript_message_usage(message, &raw) else { return .unknown(kind: header.kind) }
            return .usage(MingaTranscriptUsage(
                input: raw.input, output: raw.output, cacheRead: raw.cache_read, cacheWrite: raw.cache_write,
                costMicros: raw.cost_micros
            ))
        case 0x07:
            return .styledAssistant((0..<header.line_count).map { styledLine(message, $0) })
        case 0x0A:
            return .markdown((0..<header.block_count).compactMap { markdownBlock(message, $0) })
        case 0x09:
            return approval(message).map(Body.approval) ?? .unknown(kind: header.kind)
        case 0x04, 0x08, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F:
            return toolCall(message).map(Body.toolCall) ?? .unknown(kind: header.kind)
        default:
            return .unknown(kind: header.kind)
        }
    }

    private static func run(_ raw: CMingaMacosCore.MingaTranscriptRun) -> MingaTranscriptRun {
        MingaTranscriptRun(
            text: MingaUTF8.string(raw.text), fg: raw.fg, bg: raw.bg, flags: raw.flags,
            url: raw.has_url ? MingaUTF8.string(raw.url) : nil
        )
    }

    private static func styledLine(_ message: OpaquePointer, _ line: Int) -> [MingaTranscriptRun] {
        var count = 0
        guard minga_transcript_message_styled_line(message, line, &count) else { return [] }
        return (0..<count).compactMap { index in
            var raw = CMingaMacosCore.MingaTranscriptRun()
            guard minga_transcript_message_styled_run(message, line, index, &raw) else { return nil }
            return run(raw)
        }
    }

    private static func tableCell(_ message: OpaquePointer, _ block: Int, isHeader: Bool, row: Int, column: Int) -> [MingaTranscriptRun] {
        var count = 0
        guard minga_transcript_message_markdown_table_cell(message, block, isHeader, row, column, &count) else { return [] }
        return (0..<count).compactMap { index in
            var run = CMingaMacosCore.MingaTranscriptRun()
            guard minga_transcript_message_markdown_table_cell_run(message, block, isHeader, row, column, index, &run) else { return nil }
            return Self.run(run)
        }
    }

    private static func markdownBlock(_ message: OpaquePointer, _ block: Int) -> MingaMarkdownBlock? {
        var raw = CMingaMacosCore.MingaTranscriptMarkdownBlock()
        guard minga_transcript_message_markdown_block(message, block, &raw) else { return nil }
        let lines = (0..<raw.line_count).map { line -> [MingaTranscriptRun] in
            var count = 0
            guard minga_transcript_message_markdown_line(message, block, line, &count) else { return [] }
            return (0..<count).compactMap { index in
                var run = CMingaMacosCore.MingaTranscriptRun()
                guard minga_transcript_message_markdown_run(message, block, line, index, &run) else { return nil }
                return Self.run(run)
            }
        }
        var tableAlignments: [UInt8] = []
        var tableHeaderCells: [[MingaTranscriptRun]] = []
        var tableRows: [[[MingaTranscriptRun]]] = []
        if raw.kind == 0x08 {
            tableAlignments = (0..<raw.table_column_count).map { column in
                var alignment: UInt8 = 0
                guard minga_transcript_message_markdown_table_alignment(message, block, column, &alignment) else { return 0 }
                return alignment
            }
            tableHeaderCells = (0..<raw.table_column_count).map { column in
                tableCell(message, block, isHeader: true, row: 0, column: column)
            }
            tableRows = (0..<raw.table_row_count).map { row in
                (0..<raw.table_column_count).map { column in
                    tableCell(message, block, isHeader: false, row: row, column: column)
                }
            }
        }
        return MingaMarkdownBlock(
            id: raw.block_id, kind: raw.kind, flags: raw.flags, lines: lines, level: raw.level, indent: raw.indent,
            ordered: raw.ordered, ordinal: raw.ordinal, height: raw.height, language: MingaUTF8.string(raw.language),
            label: MingaUTF8.string(raw.label), targetPath: MingaUTF8.string(raw.target_path),
            capabilityFlags: raw.capability_flags, tableAlignments: tableAlignments,
            tableHeaderCells: tableHeaderCells, tableRows: tableRows
        )
    }

    private static func previewLines(_ message: OpaquePointer, _ count: Int) -> [String] {
        (0..<count).compactMap { index in
            var raw = CMingaMacosCore.MingaBytes()
            guard minga_transcript_message_preview_line(message, index, &raw) else { return nil }
            return MingaUTF8.string(raw)
        }
    }

    private static func toolCall(_ message: OpaquePointer) -> MingaToolCall? {
        var raw = CMingaMacosCore.MingaTranscriptToolCall()
        guard minga_transcript_message_tool_call(message, &raw) else { return nil }
        return MingaToolCall(
            styled: raw.styled, status: raw.status, isError: raw.error, collapsed: raw.collapsed,
            durationMs: raw.duration_ms, name: MingaUTF8.string(raw.name), summary: MingaUTF8.string(raw.summary),
            state: raw.state, step: MingaUTF8.string(raw.step), result: MingaUTF8.string(raw.result),
            resultLines: (0..<raw.result_line_count).map { styledLine(message, $0) },
            autoApproved: raw.auto_approved, previewKind: raw.preview_kind,
            previewLines: previewLines(message, raw.preview_line_count),
            retainedOutput: raw.has_retained_output ? MingaOffer(raw.retained_output_offer) : nil,
            folderRecovery: raw.has_folder_recovery ? MingaFolderRecovery(
                offer: MingaOffer(raw.folder_recovery_offer), label: MingaUTF8.string(raw.folder_recovery_label),
                keyHint: MingaUTF8.string(raw.folder_recovery_key_hint)
            ) : nil,
            source: raw.has_source ? MingaSourceLink(offer: MingaOffer(raw.source_offer), label: MingaUTF8.string(raw.source_label)) : nil
        )
    }

    private static func approval(_ message: OpaquePointer) -> MingaApprovalCard? {
        var raw = CMingaMacosCore.MingaTranscriptApproval()
        guard minga_transcript_message_approval(message, &raw) else { return nil }
        let access = (0..<raw.access_line_count).compactMap { index -> String? in
            var line = CMingaMacosCore.MingaBytes()
            guard minga_transcript_message_approval_access_line(message, index, &line) else { return nil }
            return MingaUTF8.string(line)
        }
        let actions = (0..<raw.action_count).compactMap { index -> MingaApprovalCard.Action? in
            var action = CMingaMacosCore.MingaTranscriptApprovalAction()
            guard minga_transcript_message_approval_action(message, index, &action) else { return nil }
            return MingaApprovalCard.Action(key: MingaUTF8.string(action.key), decision: action.decision, label: MingaUTF8.string(action.label))
        }
        return MingaApprovalCard(
            status: raw.status, name: MingaUTF8.string(raw.name), summary: MingaUTF8.string(raw.summary),
            toolCallID: MingaUTF8.string(raw.tool_call_id), sessionID: MingaUTF8.string(raw.session_id),
            requestID: MingaUTF8.string(raw.request_id), previewKind: raw.preview_kind,
            previewLines: previewLines(message, raw.preview_line_count), accessLines: access,
            ruleText: MingaUTF8.string(raw.rule_text), actions: actions,
            keyHintKeys: MingaUTF8.string(raw.key_hint_keys), keyHintAction: MingaUTF8.string(raw.key_hint_action)
        )
    }
}

/// A usage message's token counts and cost in micro-units.
public struct MingaTranscriptUsage: Sendable, Equatable {
    public let input: UInt32
    public let output: UInt32
    public let cacheRead: UInt32
    public let cacheWrite: UInt32
    public let costMicros: UInt32
}

/// One styled run. `fg` and `bg` are 0xRRGGBB; `flags` is the byte as sent (0x01 bold, 0x02 italic, 0x04 underline, 0x08 link, 0x10 code); `url` is the link's, present exactly when the link flag is set.
public struct MingaTranscriptRun: Sendable, Equatable {
    public let text: String
    public let fg: UInt32
    public let bg: UInt32
    public let flags: UInt8
    public let url: String?
}

/// One assistant markdown block. `kind` is the kind byte (0x01 paragraph, 0x02 heading, 0x03 list item, 0x04 blockquote, 0x05 rule, 0x06 spacer, 0x07 code block, 0x08 table); each kind's own fields are set and the others zero or empty.
public struct MingaMarkdownBlock: Sendable, Equatable {
    public let id: UInt32
    public let kind: UInt8
    public let flags: UInt8
    public let lines: [[MingaTranscriptRun]]
    public let level: UInt8
    public let indent: UInt8
    public let ordered: Bool
    public let ordinal: UInt32
    public let height: UInt8
    public let language: String
    public let label: String
    public let targetPath: String
    public let capabilityFlags: UInt8
    public let tableAlignments: [UInt8]
    public let tableHeaderCells: [[MingaTranscriptRun]]
    public let tableRows: [[[MingaTranscriptRun]]]

    public init(
        id: UInt32,
        kind: UInt8,
        flags: UInt8,
        lines: [[MingaTranscriptRun]],
        level: UInt8,
        indent: UInt8,
        ordered: Bool,
        ordinal: UInt32,
        height: UInt8,
        language: String,
        label: String,
        targetPath: String,
        capabilityFlags: UInt8,
        tableAlignments: [UInt8] = [],
        tableHeaderCells: [[MingaTranscriptRun]] = [],
        tableRows: [[[MingaTranscriptRun]]] = []
    ) {
        self.id = id
        self.kind = kind
        self.flags = flags
        self.lines = lines
        self.level = level
        self.indent = indent
        self.ordered = ordered
        self.ordinal = ordinal
        self.height = height
        self.language = language
        self.label = label
        self.targetPath = targetPath
        self.capabilityFlags = capabilityFlags
        self.tableAlignments = tableAlignments
        self.tableHeaderCells = tableHeaderCells
        self.tableRows = tableRows
    }
}

/// A 16-byte opaque offer, as two big-endian halves.
public struct MingaOffer: Sendable, Equatable {
    public let high: UInt64
    public let low: UInt64

    init(_ raw: CMingaMacosCore.MingaOffer) {
        var high: UInt64 = 0
        var low: UInt64 = 0
        withUnsafeBytes(of: raw.bytes) { bytes in
            for index in 0..<8 { high = high << 8 | UInt64(bytes[index]) }
            for index in 8..<16 { low = low << 8 | UInt64(bytes[index]) }
        }
        self.high = high
        self.low = low
    }
}

/// The action a tool stopped without a working folder offers.
public struct MingaFolderRecovery: Sendable, Equatable {
    public let offer: MingaOffer
    public let label: String
    public let keyHint: String
}

/// The in-app file link a finished tool call carries.
public struct MingaSourceLink: Sendable, Equatable {
    public let offer: MingaOffer
    public let label: String
}

/// A tool call, plain (`styled` false, its result in `result`) or styled (its result in `resultLines`). `status`, `autoApproved` and `previewKind` are the wire bytes; `state` is the design-token state byte.
public struct MingaToolCall: Sendable, Equatable {
    public let styled: Bool
    public let status: UInt8
    public let isError: Bool
    public let collapsed: Bool
    public let durationMs: UInt32
    public let name: String
    public let summary: String
    public let state: UInt8
    public let step: String
    public let result: String
    public let resultLines: [[MingaTranscriptRun]]
    public let autoApproved: UInt8
    public let previewKind: UInt8
    public let previewLines: [String]
    public let retainedOutput: MingaOffer?
    public let folderRecovery: MingaFolderRecovery?
    public let source: MingaSourceLink?
}

/// A tool call waiting for the user's decision. Each action's `decision` is the `agent_approval_decision` byte; `keyHintKeys` is empty while the card's own keys answer it.
public struct MingaApprovalCard: Sendable, Equatable {
    public struct Action: Sendable, Equatable {
        public let key: String
        public let decision: UInt8
        public let label: String
    }

    public let status: UInt8
    public let name: String
    public let summary: String
    public let toolCallID: String
    public let sessionID: String
    public let requestID: String
    public let previewKind: UInt8
    public let previewLines: [String]
    public let accessLines: [String]
    public let ruleText: String
    public let actions: [Action]
    public let keyHintKeys: String
    public let keyHintAction: String
}

/// What a `gui_agent_transcript_details` (0xB9) said about one message: a tool call's exact line counts, the file an edit approval names, when a running tool started (Unix milliseconds), the key that stops it, the message's BEAM-formatted local time and its reply footer. The texts are display text, shown with U+FFFD where the BEAM's bytes are not UTF-8; an empty one is absent. The footer kind is held as sent: 1 is waiting and 2 is changed; 0, or a kind the protocol does not name, is no footer.
public struct MingaTranscriptDetails: Sendable, Equatable {
    /// A tool call's exact added and removed line counts.
    public struct DiffCounts: Sendable, Equatable {
        public let added: UInt32
        public let removed: UInt32

        public init(added: UInt32, removed: UInt32) {
            self.added = added
            self.removed = removed
        }
    }

    /// `nil` when the BEAM recorded no counts.
    public let diffCounts: DiffCounts?
    public let editFilename: String
    /// `nil` when the tool has no clock anchor.
    public let startedAtUnixMs: UInt64?
    public let stopKey: String
    /// The local time the BEAM formatted for the message, empty when it recorded none.
    public let timestamp: String
    public let footerKind: UInt8
    public let footerLabel: String
    public let footerDuration: String
    /// The message's Unix-millisecond wall-clock timestamp, or `0` when absent.
    public let occurredAtUnixMs: UInt64
    /// The authoritative 1-based user turn number, or `0` for non-user entries and unset details.
    public let turnNumber: UInt32

    public init(
        diffCounts: DiffCounts?, editFilename: String, startedAtUnixMs: UInt64?, stopKey: String,
        timestamp: String = "", footerKind: UInt8 = 0, footerLabel: String = "", footerDuration: String = "",
        occurredAtUnixMs: UInt64 = 0, turnNumber: UInt32 = 0
    ) {
        self.diffCounts = diffCounts
        self.editFilename = editFilename
        self.startedAtUnixMs = startedAtUnixMs
        self.stopKey = stopKey
        self.timestamp = timestamp
        self.footerKind = footerKind
        self.footerLabel = footerLabel
        self.footerDuration = footerDuration
        self.occurredAtUnixMs = occurredAtUnixMs
        self.turnNumber = turnNumber
    }

    init(_ raw: CMingaMacosCore.MingaTranscriptDetails) {
        self.init(
            diffCounts: raw.has_diff ? DiffCounts(added: raw.lines_added, removed: raw.lines_removed) : nil,
            editFilename: MingaText.display(raw.edit_filename),
            startedAtUnixMs: raw.started_at_unix_ms == 0 ? nil : raw.started_at_unix_ms,
            stopKey: MingaText.display(raw.stop_key),
            timestamp: MingaText.display(raw.timestamp),
            footerKind: raw.footer_kind,
            footerLabel: MingaText.display(raw.footer_label),
            footerDuration: MingaText.display(raw.footer_duration),
            occurredAtUnixMs: raw.occurred_at_unix_ms,
            turnNumber: raw.turn_number
        )
    }
}

/// Text the core guarantees is UTF-8, copied out of a borrowed slice.
enum MingaUTF8 {
    static func string(_ bytes: CMingaMacosCore.MingaBytes) -> String {
        guard bytes.len > 0, let pointer = bytes.ptr else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: bytes.len), as: UTF8.self)
    }
}

// MARK: - Subagent peek metadata

/// The committed subagent peek (`gui_subagent_peek`, 0xAF): its parent window, its started steps and the open pane. Its child transcript is the conversation snapshot's `.peek` transcript, which the same frames set.
public struct MingaSubagentPeek: Sendable, Equatable {
    public struct Step: Sendable, Equatable {
        public let entryID: UInt32
        public let token: String
        public let label: String
        public let report: String
    }

    public struct Sibling: Sendable, Equatable {
        public let token: String
        public let title: String
        public let state: UInt8
    }

    /// The open pane. `state` is the design-token state byte and `flags` the byte as sent.
    public struct Pane: Sendable, Equatable {
        public let windowID: UInt16
        public let parentRect: MingaCellRect
        public let peekRect: MingaCellRect
        public let token: String
        public let parent: String
        public let title: String
        public let state: UInt8
        public let elapsed: String
        public let index: UInt16
        public let siblings: [Sibling]
        public let brief: String
        public let result: String
        public let prompt: String
        public let cursorRow: UInt32
        public let cursorColumn: UInt32
        public let flags: UInt8
        public let notice: String
        /// Whether `prompt` shows U+FFFD for bytes that are not UTF-8, so a byte offset measured in it names no byte of the BEAM's draft.
        public let promptIsLossy: Bool
    }

    public let parentWindowID: UInt16
    public let steps: [Step]
    public let pane: Pane?
}

extension MingaChromeSnapshot {
    /// The committed subagent peek, or `nil` when none is open: no frame since the last keyframe sent one with a pane or a step.
    public var subagentPeek: MingaSubagentPeek? {
        var raw = CMingaMacosCore.MingaSubagentPeek()
        guard minga_chrome_snapshot_subagent_peek(handle, &raw) else { return nil }
        let steps = (0..<raw.step_count).compactMap { index -> MingaSubagentPeek.Step? in
            var step = CMingaMacosCore.MingaSubagentPeekStep()
            guard minga_chrome_snapshot_subagent_peek_step(handle, index, &step) else { return nil }
            // A token is an identity the shell selects by and sends back, so one that is not UTF-8 reads as empty; the label and report are display text.
            return MingaSubagentPeek.Step(
                entryID: step.entry_id, token: MingaText.string(step.token), label: MingaText.display(step.label),
                report: MingaText.display(step.report)
            )
        }
        var pane: MingaSubagentPeek.Pane?
        var rawPane = CMingaMacosCore.MingaSubagentPeekPane()
        if raw.has_pane, minga_chrome_snapshot_subagent_peek_pane(handle, &rawPane) {
            let siblings = (0..<rawPane.sibling_count).compactMap { index -> MingaSubagentPeek.Sibling? in
                var sibling = CMingaMacosCore.MingaSubagentPeekSibling()
                guard minga_chrome_snapshot_subagent_peek_sibling(handle, index, &sibling) else { return nil }
                return MingaSubagentPeek.Sibling(token: MingaText.string(sibling.token), title: MingaText.display(sibling.title), state: sibling.state)
            }
            pane = MingaSubagentPeek.Pane(
                windowID: rawPane.window_id, parentRect: MingaCellRect(rawPane.parent_rect),
                peekRect: MingaCellRect(rawPane.peek_rect), token: MingaText.string(rawPane.token),
                parent: MingaText.display(rawPane.parent), title: MingaText.display(rawPane.title), state: rawPane.state,
                elapsed: MingaText.display(rawPane.elapsed), index: rawPane.index, siblings: siblings,
                brief: MingaText.display(rawPane.brief), result: MingaText.display(rawPane.result),
                prompt: MingaText.display(rawPane.prompt), cursorRow: rawPane.cursor_row,
                cursorColumn: rawPane.cursor_column, flags: rawPane.flags, notice: MingaText.display(rawPane.notice),
                promptIsLossy: MingaText.isLossy(rawPane.prompt)
            )
        }
        return MingaSubagentPeek(parentWindowID: raw.parent_window_id, steps: steps, pane: pane)
    }

    /// Whether this snapshot holds the very subagent peek `previous` holds, so no frame between them sent it again (even unchanged). `nil` stands for the empty chrome before any frame.
    public func hasSameSubagentPeek(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_subagent_peek(handle, previous?.handle)
    }

    /// The committed `gui_subagent_peek_details` (0xC4) matched to the open pane, or `nil`.
    public var subagentPeekDetails: MingaSubagentPeekDetails? {
        var raw = CMingaMacosCore.MingaSubagentPeekDetails()
        guard minga_chrome_snapshot_subagent_peek_details(handle, &raw) else { return nil }
        let blocks = (0..<raw.brief_block_count).compactMap { blockIndex -> MingaSubagentPeekDetails.Block? in
            var rawBlock = CMingaMacosCore.MingaBriefMarkdownBlock()
            guard minga_chrome_snapshot_subagent_peek_brief_block(handle, blockIndex, &rawBlock) else { return nil }
            let runs = (0..<rawBlock.run_count).compactMap { runIndex -> MingaSubagentPeekDetails.Run? in
                var rawRun = CMingaMacosCore.MingaBriefStyledRun()
                guard minga_chrome_snapshot_subagent_peek_brief_run(handle, blockIndex, runIndex, &rawRun) else { return nil }
                return Self.briefRun(rawRun)
            }
            let lines = (0..<rawBlock.line_count).compactMap { lineIndex -> [MingaSubagentPeekDetails.Run]? in
                var len: Int = 0
                guard minga_chrome_snapshot_subagent_peek_brief_line_len(handle, blockIndex, lineIndex, &len) else { return nil }
                return (0..<len).compactMap { runIndex in
                    var rawRun = CMingaMacosCore.MingaBriefStyledRun()
                    guard minga_chrome_snapshot_subagent_peek_brief_line_run(handle, blockIndex, lineIndex, runIndex, &rawRun) else { return nil }
                    return Self.briefRun(rawRun)
                }
            }
            let headerCells = (0..<rawBlock.header_cell_count).compactMap { colIndex -> MingaSubagentPeekDetails.HeaderCell? in
                var rawCell = CMingaMacosCore.MingaBriefTableHeaderCell()
                guard minga_chrome_snapshot_subagent_peek_brief_table_header(handle, blockIndex, colIndex, &rawCell) else { return nil }
                let cellRuns = (0..<rawCell.run_count).compactMap { runIndex -> MingaSubagentPeekDetails.Run? in
                    var rawRun = CMingaMacosCore.MingaBriefStyledRun()
                    guard minga_chrome_snapshot_subagent_peek_brief_table_header_run(handle, blockIndex, colIndex, runIndex, &rawRun) else { return nil }
                    return Self.briefRun(rawRun)
                }
                return MingaSubagentPeekDetails.HeaderCell(alignment: rawCell.alignment, runs: cellRuns)
            }
            let rows = (0..<rawBlock.row_count).compactMap { rowIndex -> [[MingaSubagentPeekDetails.Run]]? in
                return (0..<rawBlock.header_cell_count).compactMap { colIndex in
                    var len: Int = 0
                    guard minga_chrome_snapshot_subagent_peek_brief_table_cell_len(handle, blockIndex, rowIndex, colIndex, &len) else { return nil }
                    return (0..<len).compactMap { runIndex in
                        var rawRun = CMingaMacosCore.MingaBriefStyledRun()
                        guard minga_chrome_snapshot_subagent_peek_brief_table_cell_run(handle, blockIndex, rowIndex, colIndex, runIndex, &rawRun) else { return nil }
                        return Self.briefRun(rawRun)
                    }
                }
            }
            return MingaSubagentPeekDetails.Block(
                blockID: rawBlock.block_id,
                kind: rawBlock.kind,
                level: rawBlock.level,
                flags: rawBlock.flags,
                number: rawBlock.number,
                language: MingaText.display(rawBlock.language),
                code: MingaText.display(rawBlock.code),
                runs: runs,
                lines: lines,
                headerCells: headerCells,
                rows: rows
            )
        }
        return MingaSubagentPeekDetails(
            windowID: raw.window_id,
            token: MingaText.string(raw.token),
            assignment: MingaText.display(raw.assignment),
            model: MingaText.display(raw.model),
            modelSource: raw.model_source,
            thinkingLevel: MingaText.display(raw.thinking_level),
            thinkingSource: raw.thinking_source,
            briefBlocks: blocks
        )
    }

    /// Whether this snapshot holds the very `gui_subagent_peek_details` `previous` holds.
    public func hasSameSubagentPeekDetails(as previous: MingaChromeSnapshot?) -> Bool {
        minga_chrome_snapshot_same_subagent_peek_details(handle, previous?.handle)
    }

    private static func briefRun(_ raw: CMingaMacosCore.MingaBriefStyledRun) -> MingaSubagentPeekDetails.Run {
        MingaSubagentPeekDetails.Run(
            text: MingaText.display(raw.text),
            fg: raw.fg,
            bg: raw.bg,
            flags: raw.flags,
            url: MingaText.string(raw.url)
        )
    }
}

/// The committed `gui_subagent_peek_details` (0xC4).
public struct MingaSubagentPeekDetails: Sendable, Equatable {
    public struct Run: Sendable, Equatable {
        public let text: String
        public let fg: UInt32
        public let bg: UInt32
        public let flags: UInt8
        public let url: String
    }

    public struct HeaderCell: Sendable, Equatable {
        public let alignment: UInt8
        public let runs: [Run]
    }

    public struct Block: Sendable, Equatable {
        public let blockID: UInt32
        public let kind: UInt8
        public let level: UInt8
        public let flags: UInt8
        public let number: UInt32
        public let language: String
        public let code: String
        public let runs: [Run]
        public let lines: [[Run]]
        public let headerCells: [HeaderCell]
        public let rows: [[[Run]]]
    }

    public let windowID: UInt16
    public let token: String
    public let assignment: String
    public let model: String
    public let modelSource: UInt8
    public let thinkingLevel: String
    public let thinkingSource: UInt8
    public let briefBlocks: [Block]
}
