/// Observable agent chat state driven by BEAM gui_agent_chat messages.

import SwiftUI
import MingaProtocol

/// A displayable chat message for SwiftUI rendering.
nonisolated public enum ChatMessageEntry: Identifiable, Sendable {
    case user(id: Int, text: String)
    /// A message sent into a working turn, which Minga read after a step: drawn inside that reply, marked sent now.
    case sentNow(id: Int, text: String)
    case assistant(id: Int, text: String)
    /// Assistant message with pre-styled text runs from the BEAM (tree-sitter or markdown parser).
    case styledAssistant(id: Int, lines: [[Wire.StyledTextRun]])
    /// Assistant message with BEAM-authored semantic markdown blocks.
    case assistantMarkdown(id: Int, blocks: [Wire.AgentMarkdownBlock])
    case thinking(id: Int, text: String, collapsed: Bool, durationMs: UInt32 = 0)
    case toolCall(id: Int, name: String, summary: String, status: UInt8, isError: Bool, collapsed: Bool, autoApprovedScope: UInt8, durationMs: UInt32, result: String, previewKind: UInt8, previewLines: [String], retainedOutputOffer: Wire.RetainedOutputOffer? = nil, sourceOffer: Wire.TranscriptSourceOffer? = nil, step: Wire.ToolStep = Wire.ToolStep())
    case styledToolCall(id: Int, name: String, summary: String, status: UInt8, isError: Bool, collapsed: Bool, autoApprovedScope: UInt8, durationMs: UInt32, resultLines: [[Wire.StyledTextRun]], previewKind: UInt8, previewLines: [String], retainedOutputOffer: Wire.RetainedOutputOffer? = nil, sourceOffer: Wire.TranscriptSourceOffer? = nil, step: Wire.ToolStep = Wire.ToolStep())
    case approvalToolCall(id: Int, name: String, summary: String, toolCallId: String, sessionId: String, requestId: String, previewKind: UInt8, previewLines: [String], offer: Wire.ApprovalOffer)
    case system(id: Int, text: String, isError: Bool)
    case usage(id: Int, input: UInt32, output: UInt32, cacheRead: UInt32, cacheWrite: UInt32, costMicros: UInt32)

    public var id: Int {
        switch self {
        case .user(let id, _), .sentNow(let id, _), .assistant(let id, _), .styledAssistant(let id, _),
             .assistantMarkdown(let id, _),
             .thinking(let id, _, _, _),
             .toolCall(let id, _, _, _, _, _, _, _, _, _, _, _, _, _),
             .styledToolCall(let id, _, _, _, _, _, _, _, _, _, _, _, _, _),
             .approvalToolCall(let id, _, _, _, _, _, _, _, _),
             .system(let id, _, _),
             .usage(let id, _, _, _, _, _):
            return id
        }
    }

}

/// One immutable transcript the shell presents, read by index. The shared Rust core's committed transcript implements it in `MingaCore`; previews and tests seed an array.
///
/// `entry(at:)` and `entryID(at:)` must describe the same transcript for the source's whole life, so a view that evaluates after a newer frame still reads the transcript it was given.
public protocol AgentTranscriptSource: AnyObject {
    var count: Int { get }
    func entry(at index: Int) -> ChatMessageEntry
    /// The BEAM id of entry `index`, read without building the entry.
    func entryID(at index: Int) -> Int
    /// Entry `index`'s local time and reply footer, which the details companion (0xB9) attached to it; nil when it has neither.
    func presentation(at index: Int) -> Wire.AgentTurnPresentation?
}

/// Read-only transcript entries with stable value semantics: an array a preview or test seeded, or a transcript the shared Rust core committed.
///
/// Integer indexes are stable within one value. A core transcript holds the entries `MingaCore` built from the core's committed transcript, sharing every entry it keeps with the transcript before it, so a frame builds and copies only the messages it added (`MingaCore`'s `CoreTranscriptProjection`).
public struct AgentTranscriptMessages: @MainActor BidirectionalCollection {
    public typealias Index = Int
    public typealias Element = ChatMessageEntry

    private enum Storage {
        case entries([ChatMessageEntry], presentations: [Wire.AgentTurnPresentation?])
        case source(any AgentTranscriptSource)
    }

    private let storage: Storage

    /// A transcript that holds `entries`, each with the presentation at its index in `presentations` (none past its end).
    public init(entries: [ChatMessageEntry], presentations: [Wire.AgentTurnPresentation?] = []) {
        storage = .entries(entries, presentations: presentations)
    }

    /// A transcript read from `source`.
    public init(source: any AgentTranscriptSource) {
        storage = .source(source)
    }

    public static var empty: AgentTranscriptMessages { AgentTranscriptMessages(entries: []) }

    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public var count: Int {
        switch storage {
        case .entries(let entries, _): entries.count
        case .source(let source): source.count
        }
    }

    public func index(after index: Int) -> Int { index + 1 }
    public func index(before index: Int) -> Int { index - 1 }

    public subscript(index: Int) -> ChatMessageEntry {
        precondition(index >= startIndex && index < endIndex, "transcript index out of bounds")
        switch storage {
        case .entries(let entries, _): return entries[index]
        case .source(let source): return source.entry(at: index)
        }
    }

    /// Stable message identity at `index`, read without building the message.
    func identity(at index: Int) -> Int {
        precondition(index >= startIndex && index < endIndex, "transcript index out of bounds")
        switch storage {
        case .entries(let entries, _): return entries[index].id
        case .source(let source): return source.entryID(at: index)
        }
    }

    /// Entry `index`'s local time and reply footer; nil when it has neither.
    public func presentation(at index: Int) -> Wire.AgentTurnPresentation? {
        precondition(index >= startIndex && index < endIndex, "transcript index out of bounds")
        switch storage {
        case .entries(_, let presentations): return index < presentations.count ? presentations[index] : nil
        case .source(let source): return source.presentation(at: index)
        }
    }

    /// In-order iterator over the entries, which can also hand out each entry's presentation.
    public struct Iterator: IteratorProtocol {
        private let messages: AgentTranscriptMessages
        private var offset = 0

        fileprivate init(_ messages: AgentTranscriptMessages) {
            self.messages = messages
        }

        public mutating func next() -> ChatMessageEntry? {
            guard offset < messages.count else { return nil }
            defer { offset += 1 }
            return messages[offset]
        }

        /// The next entry with its local time and reply footer.
        mutating func nextWithPresentation() -> (ChatMessageEntry, Wire.AgentTurnPresentation?)? {
            guard offset < messages.count else { return nil }
            defer { offset += 1 }
            return (messages[offset], messages.presentation(at: offset))
        }
    }

    public func makeIterator() -> Iterator { Iterator(self) }

    /// In-order iterator over message identities.
    struct IdentityIterator: IteratorProtocol {
        private let messages: AgentTranscriptMessages
        private var offset = 0

        fileprivate init(_ messages: AgentTranscriptMessages) {
            self.messages = messages
        }

        mutating func next() -> Int? {
            guard offset < messages.count else { return nil }
            defer { offset += 1 }
            return messages.identity(at: offset)
        }
    }

    func makeIdentityIterator() -> IdentityIterator { IdentityIterator(self) }
}

/// Persistent working-folder and remote-host attribution for the open chat's composer badge (section 0x1C).
/// One retained draft text-snapshot item shown as a chip with filename and Remove action (section 0x20, v161, #6700).
nonisolated public struct AgentDraftAttachmentItem: Equatable, Sendable, Identifiable {
    public enum Kind: UInt8, Equatable, Sendable {
        case selection = 0
        case buffer = 1
        case file = 2
        case diagnostics = 3

        public init?(wire: UInt8) {
            self.init(rawValue: wire)
        }

        public var sourceDescription: String {
            switch self {
            case .selection: "Selection"
            case .buffer: "Buffer"
            case .file: "File"
            case .diagnostics: "Diagnostics"
            }
        }
    }

    public let rowID: UInt64
    public let kind: Kind
    public let label: String
    public let byteSize: UInt32

    public var id: UInt64 { rowID }

    public init(rowID: UInt64, kind: Kind, label: String, byteSize: UInt32) {
        self.rowID = rowID
        self.kind = kind
        self.label = label
        self.byteSize = byteSize
    }

    public var formattedByteSize: String {
        if byteSize < 1024 {
            return "\(byteSize) B"
        }
        let kib = Int((Double(byteSize) / 1024.0).rounded(.up))
        return "\(kib) KiB"
    }
}

/// Optional inline recovery action attached to one `gui_agent_transcript` error row (`0x05`, `level = 1`, section `0x1D`, v157, #6515).
nonisolated public struct AgentSendErrorRecovery: Equatable, Sendable {
    public enum Kind: UInt8, Equatable, Sendable {
        case retry = 1
        case signIn = 2
        case chooseModel = 3
        case openMessages = 4

        public init?(wire: UInt8) {
            self.init(rawValue: wire)
        }

        public var actionID: String {
            switch self {
            case .retry: "retry"
            case .signIn: "sign_in"
            case .chooseModel: "choose_model"
            case .openMessages: "open_messages"
            }
        }
    }

    public let messageID: UInt32
    public let offer: UInt64
    public let kind: Kind
    public let actionLabel: String
    public let pending: Bool

    public init(messageID: UInt32, offer: UInt64, kind: Kind, actionLabel: String, pending: Bool = false) {
        self.messageID = messageID
        self.offer = offer
        self.kind = kind
        self.actionLabel = actionLabel
        self.pending = pending
    }
}

nonisolated public struct AgentWorkingFolder: Equatable, Sendable {
    public enum Kind: UInt8, Equatable, Sendable {
        case unavailable = 0
        case scratch = 1
        case project = 2
        case folder = 3

        public init(wire: UInt8) {
            self = Kind(rawValue: wire) ?? .unavailable
        }
    }

    public enum RemoteStatus: UInt8, Equatable, Sendable {
        case local = 0
        case connected = 1
        case reconnecting = 2
        case disconnected = 3
        case ended = 4
        case unavailable = 5

        public init(wire: UInt8) {
            self = RemoteStatus(rawValue: wire) ?? .local
        }

        public var statusWord: String? {
            switch self {
            case .local, .connected: nil
            case .reconnecting: "reconnecting"
            case .disconnected: "offline"
            case .ended: "ended"
            case .unavailable: "unavailable"
            }
        }
    }

    public let kind: Kind
    public let label: String
    public let path: String
    public let detail: String
    public let canMove: Bool
    public let remoteHost: String
    public let remoteStatus: RemoteStatus

    public init(
        kind: Kind,
        label: String,
        path: String = "",
        detail: String = "",
        canMove: Bool = false,
        remoteHost: String = "",
        remoteStatus: RemoteStatus = .local
    ) {
        self.kind = kind
        self.label = label
        self.path = path
        self.detail = detail
        self.canMove = canMove
        self.remoteHost = remoteHost
        self.remoteStatus = remoteStatus
    }

    public var isRemote: Bool { !remoteHost.isEmpty }

    /// The short folder kind prefix that must stay legible even at narrow pane widths.
    public var kindPrefix: String {
        if let separator = label.range(of: " · ") {
            return String(label[..<separator.lowerBound])
        }
        if !label.isEmpty { return label }
        return switch kind {
        case .scratch: "Scratch"
        case .project: "Project"
        case .folder: "Folder"
        case .unavailable: "No folder"
        }
    }

    /// The trailing folder name (without the leading `" · "`) that truncates first in narrow panes.
    public var nameSuffix: String? {
        guard let separator = label.range(of: " · ") else { return nil }
        let suffix = String(label[separator.upperBound...])
        return suffix.isEmpty ? nil : suffix
    }

    /// Primary heading shown inside the working-folder popover: the folder name when available, falling back to the badge label or kind prefix for Scratch and unavailable states.
    public var popoverHeading: String {
        if let nameSuffix, !nameSuffix.isEmpty {
            return nameSuffix
        }
        if !label.isEmpty {
            return label
        }
        return kindPrefix
    }

    /// Technical kind tag shown beside the popover heading when the heading already displays the folder name.
    public var popoverKindTag: String? {
        guard kind == .project || kind == .folder else { return nil }
        guard let nameSuffix, !nameSuffix.isEmpty else { return nil }
        return kindPrefix
    }

    /// Remote host and status text when attached to a headless server, e.g. `"devbox"` or `"devbox (reconnecting)"`.
    public var remoteSummary: String? {
        guard isRemote else { return nil }
        if let word = remoteStatus.statusWord {
            return "\(remoteHost) (\(word))"
        }
        return remoteHost
    }

    /// Concise multi-line tooltip covering label, remote attribution, full path, and detail explanation.
    public var tooltipText: String {
        var lines: [String] = []
        lines.append(label.isEmpty ? kindPrefix : label)
        if let remoteSummary {
            lines.append("Remote · \(remoteSummary)")
        }
        if !path.isEmpty {
            lines.append(path)
        }
        if !detail.isEmpty {
            lines.append(detail)
        }
        if canMove {
            lines.append("Click to inspect or move to project (SPC m p)")
        }
        return lines.joined(separator: "\n")
    }

    /// Full VoiceOver description exposing kind, name, remote host/state, full path, and detail.
    public var accessibilityValue: String {
        var parts: [String] = [label.isEmpty ? kindPrefix : label]
        if let remoteSummary {
            parts.append("Remote \(remoteSummary)")
        }
        if !path.isEmpty {
            parts.append(path)
        }
        if !detail.isEmpty {
            parts.append(detail)
        }
        return parts.joined(separator: ", ")
    }
}

@Observable
public final class AgentChatState {
    public init(visible: Bool = false, status: AgentStatus = .idle, model: String = "", thinkingLevel: String = "medium", prompt: String = "", messages: [ChatMessageEntry] = [], promptLineCount: UInt8 = 1, promptCursorLine: UInt16 = 0, promptCursorCol: UInt16 = 0, promptMode: EditorMode = .normal, promptVisibleRows: UInt8 = 1, promptCompletion: Wire.PromptCompletion? = nil) {
        self.visible = visible
        self.status = status
        self.model = model
        self.thinkingLevel = thinkingLevel
        self.prompt = prompt
        self.messages = AgentTranscriptMessages(entries: messages)
        self.promptLineCount = promptLineCount
        self.promptCursorLine = promptCursorLine
        self.promptCursorCol = promptCursorCol
        self.promptMode = promptMode
        self.promptVisibleRows = promptVisibleRows
        self.promptCompletion = promptCompletion
    }
    public var visible: Bool = false
    public private(set) var title = ""

    public func setTitle(_ title: String) {
        if self.title != title { self.title = title }
    }

    /// How full the conversation's context is; nil before it has any context.
    public private(set) var contextUsage: AgentContextUsage?

    public func setContextUsage(_ usage: AgentContextUsage?) {
        if contextUsage != usage { contextUsage = usage }
    }

    /// Secret-free route, credential profile, capabilities, and ambient context pressure (`gui_agent_chat` section `0x1F`).
    public private(set) var modelRouting: AgentModelRouting?

    public func setModelRouting(_ routing: AgentModelRouting?) {
        if modelRouting != routing { modelRouting = routing }
    }

    /// The model and thinking level the next model request will use, as the BEAM words it;
    /// empty unless a change made during a turn waits for that request.
    public private(set) var pendingModelChange: String = ""

    public func setPendingModelChange(_ label: String) {
        if pendingModelChange != label { pendingModelChange = label }
    }

    /// The thinking levels the model in use offers, lowest first, as the BEAM names them;
    /// empty when the model offers none, and the header then shows no thinking control.
    public private(set) var thinkingOptions: [AgentThinkingOption] = []

    public func setThinkingOptions(_ options: [AgentThinkingOption]) {
        if thinkingOptions != options { thinkingOptions = options }
    }
    /// Whether the conversation's pane carries the split pane header above its content, and whether it is the focused
    /// window, as the BEAM decides it (ADR-0009). `none` while the conversation fills the window, which has no header.
    public private(set) var paneLabel: AgentPaneLabel = .none

    public func setPaneLabel(_ label: AgentPaneLabel) {
        if paneLabel != label { paneLabel = label }
    }

    /// Target window identity `{windowID, generation}` for clicking a split conversation header to focus it.
    public private(set) var paneTarget: AgentPaneTarget?

    public func setPaneTarget(_ target: AgentPaneTarget?) {
        if paneTarget != target { paneTarget = target }
    }

    public private(set) var sessionStartedAtUnixMs: UInt64?
    public private(set) var replyReviewKey: String?

    public func setReplyChrome(_ chrome: AgentChatReplyChrome?) {
        if sessionStartedAtUnixMs != chrome?.sessionStartedAtUnixMs { sessionStartedAtUnixMs = chrome?.sessionStartedAtUnixMs }
        if replyReviewKey != chrome?.reviewKey { replyReviewKey = chrome?.reviewKey }
    }

    /// The model pill's label, "Sonnet 5 · Low", as the BEAM authors it; empty when the chat names no model yet.
    public private(set) var modelPill: String = ""

    /// Persistent working-folder and remote-host attribution for the composer badge (section 0x1C).
    public private(set) var workingFolder: AgentWorkingFolder?

    public func setWorkingFolder(_ folder: AgentWorkingFolder?) {
        if workingFolder != folder { workingFolder = folder }
    }

    /// Optional inline recovery action attached to one `gui_agent_transcript` error row (section 0x1D, v157, #6515).
    public private(set) var sendErrorRecovery: AgentSendErrorRecovery?

    public func setSendErrorRecovery(_ recovery: AgentSendErrorRecovery?) {
        if sendErrorRecovery != recovery { sendErrorRecovery = recovery }
    }

    /// Retained draft text-snapshot items shown as chips with filename and Remove action (section 0x20, v161, #6700).
    public private(set) var draftAttachmentItems: [AgentDraftAttachmentItem] = []

    public func setDraftAttachmentItems(_ items: [AgentDraftAttachmentItem]) {
        if draftAttachmentItems != items { draftAttachmentItems = items }
    }

    public func setModelPill(_ label: String) {
        if modelPill != label { modelPill = label }
    }

    // ── Transcript keyboard focus (section 0x1B) ──

    /// One-shot transcript scroll commands delivered in section 0x1B (`docs/GUI_PROTOCOL.md`).
    enum TranscriptScrollCommand: UInt8, Equatable, Sendable {
        case pageDown = 1
        case pageUp = 2
        case bottom = 3
        case top = 4
    }

    /// Stable entry id holding transcript keyboard focus (0 when none).
    public private(set) var focusedEntryID: UInt32 = 0
    /// Focused fenced code block index (-1 for whole entry or activity rail).
    public private(set) var focusedBlockIndex: Int32 = -1
    /// Entry id of the activity rail targeted by the one-shot toggle signal (0 when none).
    public private(set) var railToggleEntryID: UInt32 = 0
    /// Monotonically increasing generation for the one-shot rail toggle signal (0 when none).
    public private(set) var railToggleGen: UInt32 = 0
    /// One-shot transcript scroll command byte (0 none, 1 page_down, 2 page_up, 3 bottom, 4 top).
    public private(set) var scrollCmd: UInt8 = 0
    /// Monotonically increasing generation for the one-shot transcript scroll command (0 when none).
    public private(set) var scrollGen: UInt32 = 0
    /// Per-conversation baseline for `railToggleGen` (`docs/GUI_PROTOCOL.md` section 0x1B). Reset to nil on epoch change and hide.
    private var lastRailToggleGen: UInt32?
    /// Per-conversation baseline for `scrollGen` (`docs/GUI_PROTOCOL.md` section 0x1B). Reset to nil on epoch change and hide.
    private var lastScrollGen: UInt32?
    /// Pending one-shot activity rail toggle entry id latched inside `setTranscriptFocus(...)`.
    private var pendingRailToggleEntryID: UInt32 = 0
    /// Monotonic local revision bumped whenever a new rail toggle is latched so views always fire after epoch resets.
    public private(set) var pendingRailToggleRevision: UInt64 = 0
    /// Pending one-shot transcript scroll command latched inside `setTranscriptFocus(...)`.
    private var pendingScrollCommand: TranscriptScrollCommand?
    /// Monotonic local revision bumped whenever a new scroll command is latched so views always fire after epoch resets.
    public private(set) var pendingScrollCommandRevision: UInt64 = 0

    public func setTranscriptFocus(
        entryID: UInt32,
        blockIndex: Int32,
        railToggleEntryID: UInt32,
        railToggleGen: UInt32,
        scrollCmd: UInt8 = 0,
        scrollGen: UInt32 = 0
    ) {
        if focusedEntryID != entryID { focusedEntryID = entryID }
        if focusedBlockIndex != blockIndex { focusedBlockIndex = blockIndex }
        if self.railToggleEntryID != railToggleEntryID { self.railToggleEntryID = railToggleEntryID }
        if self.railToggleGen != railToggleGen { self.railToggleGen = railToggleGen }
        if self.scrollCmd != scrollCmd { self.scrollCmd = scrollCmd }
        if self.scrollGen != scrollGen { self.scrollGen = scrollGen }

        if let baseline = lastRailToggleGen {
            if railToggleGen > baseline {
                lastRailToggleGen = railToggleGen
                if railToggleEntryID > 0 {
                    pendingRailToggleEntryID = railToggleEntryID
                    pendingRailToggleRevision &+= 1
                }
            }
        } else {
            lastRailToggleGen = railToggleGen
        }

        if let baseline = lastScrollGen {
            if scrollGen > baseline {
                lastScrollGen = scrollGen
                if let command = TranscriptScrollCommand(rawValue: scrollCmd) {
                    pendingScrollCommand = command
                    pendingScrollCommandRevision &+= 1
                }
            }
        } else {
            lastScrollGen = scrollGen
        }
    }

    /// Consumes the latest latched one-shot transcript scroll command, if any.
    func consumePendingScrollCommand() -> TranscriptScrollCommand? {
        guard let command = pendingScrollCommand else { return nil }
        pendingScrollCommand = nil
        return command
    }

    /// Consumes the latest latched one-shot rail toggle signal, if any.
    /// Returns true if a rail fold state was toggled.
    @discardableResult
    func applyPendingRailToggle(in segments: [AgentTranscriptSegment], messages: AgentTranscriptMessages) -> Bool {
        guard pendingRailToggleEntryID > 0 else { return false }
        let targetID = Int(pendingRailToggleEntryID)
        pendingRailToggleEntryID = 0
        for segment in segments {
            guard case .rail(let firstMessageID) = segment.id,
                  firstMessageID == targetID,
                  case .rail(let range, let isActivePhase, _) = segment.kind else { continue }

            let entries = Array(messages[range])
            let currentChoices = railChoices(firstMessageID: firstMessageID)
            let foldState = AgentActivityRailView.resolveFoldState(entries: entries, choices: currentChoices)
            let isWorking = isActivePhase || entries.contains { AgentActivityRailView.spineState(of: $0) == .working }
            let attentionIDs = AgentActivityRailView.attentionEntryIDs(in: entries)
            setRailFolded(
                !foldState.folded,
                firstMessageID: firstMessageID,
                isWorking: isWorking,
                acknowledgedAttentionIDs: attentionIDs
            )
            return true
        }
        return false
    }
    public private(set) var conversationRect: GUICellRect?

    public func placeConversation(_ rect: GUICellRect?) {
        if conversationRect != rect { conversationRect = rect }
    }
    public var status: AgentStatus = .idle
    public var model: String = ""
    public var thinkingLevel: String = "medium"
    public var prompt: String = ""
    /// Resident transcript entries in presentation order, as the last published frame left them.
    public private(set) var messages: AgentTranscriptMessages = .empty

    struct RailChoices {
        fileprivate(set) var foldOverride: Bool?
        fileprivate(set) var acknowledgedAttentionIDs: Set<Int> = []
        fileprivate var wasWorking = false
    }

    // Only interacted-with rails have an entry. The first message ID stays
    // stable as steps arrive and the lazy transcript recreates its views.
    private var railChoicesByID: [Int: RailChoices] = [:]

    func railChoices(firstMessageID: Int) -> RailChoices {
        railChoicesByID[firstMessageID] ?? RailChoices()
    }

    func setRailFolded(
        _ folded: Bool,
        firstMessageID: Int,
        isWorking: Bool,
        acknowledgedAttentionIDs: some Sequence<Int> = []
    ) {
        var choices = railChoices(firstMessageID: firstMessageID)
        choices.foldOverride = folded
        choices.acknowledgedAttentionIDs.formUnion(acknowledgedAttentionIDs)
        choices.wasWorking = isWorking
        railChoicesByID[firstMessageID] = choices
    }

    /// Reconcile against all segments, not just rows that are mounted. A
    /// working rail can finish while the user is reading elsewhere, or gain a
    /// new failed, stopped, or folder-recovery step after a manual fold.
    func reconcileRailChoices(in segments: [AgentTranscriptSegment], messages: AgentTranscriptMessages) {
        guard !railChoicesByID.isEmpty else { return }
        for segment in segments {
            guard case .rail(let firstMessageID) = segment.id,
                  let choices = railChoicesByID[firstMessageID],
                  case .rail(let range, let isActivePhase, _) = segment.kind else { continue }

            let entries = messages[range]
            let isWorking = isActivePhase || entries.contains { AgentActivityRailView.spineState(of: $0) == .working }
            let unacknowledged = AgentActivityRailView.unacknowledgedAttentionID(
                in: entries,
                acknowledged: choices.acknowledgedAttentionIDs
            )
            if unacknowledged != nil && choices.foldOverride == true {
                railChoicesByID[firstMessageID]?.foldOverride = nil
                railChoicesByID[firstMessageID]?.wasWorking = isWorking
                continue
            }
            guard choices.wasWorking != isWorking else { continue }

            if !isWorking && !AgentActivityRailView.keepsOpenWhenFinished(entries) {
                railChoicesByID.removeValue(forKey: firstMessageID)
            } else {
                railChoicesByID[firstMessageID]?.wasWorking = isWorking
            }
        }
    }

    /// Seeds the message list directly for previews and view tests, which have no shared core. Production
    /// transcripts come from the core's committed conversation through `publishTranscript`.
    public func seed(messages: [ChatMessageEntry]) {
        publishTranscript(AgentTranscriptMessages(entries: messages), epoch: 0, truncated: false)
    }

    /// Transcript epoch of the resident stream currently held in `messages` (0x86).
    public private(set) var transcriptEpoch: UInt32 = 0

    /// True when older messages sit outside the resident byte-cap window (0x86
    /// `truncated` flag). A UI hint that the visible history is not the full session.
    public private(set) var transcriptTruncated = false

    /// The single authority for "the transcript changed". It advances only when
    /// a transcript is published (a frame that changed it, hide, seed), so
    /// chrome and composer updates never invalidate transcript readers.
    public private(set) var transcriptRevision: UInt64 = 0

    // ── Prompt cell-grid metadata (for Metal rendering) ──

    /// Number of logical lines in the prompt buffer.
    public var promptLineCount: UInt8 = 1
    /// Cursor row within the prompt buffer.
    public var promptCursorLine: UInt16 = 0
    /// Cursor column within the prompt buffer.
    public var promptCursorCol: UInt16 = 0
    public var promptMode: EditorMode = .normal
    public private(set) var promptFocused = false
    /// Number of visible rows in the prompt (after wrapping, clamped to max).
    public var promptVisibleRows: UInt8 = 1
    public private(set) var draftAttachmentCount: UInt8 = 0
    public private(set) var draftAttachmentOffer: UInt64 = 0
    public private(set) var question: AgentQuestionOffer?
    public private(set) var stopTarget: AgentStopTarget?
    public private(set) var stopping = false
    public private(set) var continueTarget: AgentStopTarget?
    public private(set) var promptPresentation: UInt64 = 0
    public private(set) var queueTarget: AgentQueueTarget?
    public private(set) var lifecycle: AgentChatLifecycle = .conversation
    /// The focused composer's key hints, as the BEAM authors them; empty while the composer does not have focus.
    public private(set) var composerHints: [AgentComposerHint] = []
    /// Last editing model observed from non-completion focused composer hints (`true` for Vim, `false` for CUA).
    /// Retained while a completion popup replaces composer hints with `esc` -> `close`.
    public private(set) var lastFocusedComposerIsVim: Bool?
    /// Native placement metrics, derived only from accepted editor snapshots.
    public private(set) var conversationPaneGeometry: ConversationPaneGeometry?

    /// The composer and pane share the accepted physical row pitch.
    public var promptRowPitch: CGFloat { conversationPaneGeometry?.rowPitch ?? 0 }

    public func publishConversationPaneGeometry(_ geometry: ConversationPaneGeometry?) {
        if conversationPaneGeometry != geometry { conversationPaneGeometry = geometry }
    }

    /// Whether the prompt is in insert mode (for SwiftUI styling).
    public var isPromptInsertMode: Bool { promptMode.isInsert }

    // ── Prompt completion popup ──

    /// Active completion popup for @-mention or /slash commands. Nil when no popup is showing.
    public var promptCompletion: Wire.PromptCompletion?

    public var hasActiveTurn: Bool { status.hasActiveTurn }

    /// The model name after the provider the BEAM puts before the first `:` of `model`.
    public var displayModel: String {
        guard let separator = model.firstIndex(of: ":") else { return model }
        return String(model[model.index(after: separator)...])
    }

    /// The provider the BEAM names before the first `:` of `model`, such as an extension
    /// route's display name ("Claude (subscription)") or a catalog provider; empty when the
    /// model carries none. The same split the Go TUI's session panel uses.
    public var displayProvider: String {
        guard let separator = model.firstIndex(of: ":") else { return "" }
        return String(model[..<separator])
    }

    public var thinkingLabel: String {
        if let option = thinkingOptions.first(where: { $0.level == thinkingLevel }) {
            return option.label
        }
        switch thinkingLevel {
        case "off": return "Off"
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        default: return thinkingLevel.isEmpty ? "Off" : thinkingLevel.capitalized
        }
    }

    public var thinkingIconName: String {
        switch thinkingLevel {
        case "medium": return "brain.head.profile"
        case "high", "xhigh", "max": return "brain.head.profile.fill"
        default: return "brain"
        }
    }

    /// Updates the chat chrome (visibility, status, model, prompt).
    ///
    /// Message content is the core's committed transcript, published with `publishTranscript`.
    public func update(visible: Bool, status: AgentStatus, model: String, thinkingLevel: String, prompt: String, promptLineCount: UInt8, promptCursorLine: UInt16, promptCursorCol: UInt16, promptMode: EditorMode, promptVisibleRows: UInt8, promptCompletion: Wire.PromptCompletion?, draftAttachmentCount: UInt8 = 0, draftAttachmentOffer: UInt64 = 0, question: AgentQuestionOffer? = nil, stopTarget: AgentStopTarget? = nil, stopping: Bool = false, promptPresentation: UInt64 = 0, queueTarget: AgentQueueTarget? = nil, lifecycle: AgentChatLifecycle = .conversation, composerHints: [AgentComposerHint] = [], continueTarget: AgentStopTarget? = nil, promptFocused: Bool = false) {
        if self.visible != visible { self.visible = visible }
        if self.composerHints != composerHints { self.composerHints = composerHints }
        if promptCompletion == nil && !composerHints.isEmpty {
            lastFocusedComposerIsVim = composerHints.contains {
                ($0.keys == "esc" && $0.action == "normal") || ($0.keys == "i" && $0.action == "insert")
            }
        }
        if self.lifecycle != lifecycle { self.lifecycle = lifecycle }
        if self.status != status { self.status = status }
        if self.model != model { self.model = model }
        if self.thinkingLevel != thinkingLevel { self.thinkingLevel = thinkingLevel }
        if self.prompt != prompt { self.prompt = prompt }
        if self.promptLineCount != promptLineCount { self.promptLineCount = promptLineCount }
        if self.promptCursorLine != promptCursorLine { self.promptCursorLine = promptCursorLine }
        if self.promptCursorCol != promptCursorCol { self.promptCursorCol = promptCursorCol }
        if self.promptMode != promptMode { self.promptMode = promptMode }
        if self.promptFocused != promptFocused { self.promptFocused = promptFocused }
        if self.promptVisibleRows != promptVisibleRows { self.promptVisibleRows = promptVisibleRows }
        if self.promptCompletion != promptCompletion { self.promptCompletion = promptCompletion }
        if self.draftAttachmentCount != draftAttachmentCount { self.draftAttachmentCount = draftAttachmentCount }
        if self.draftAttachmentOffer != draftAttachmentOffer { self.draftAttachmentOffer = draftAttachmentOffer }
        if self.question != question { self.question = question }
        if self.stopTarget != stopTarget { self.stopTarget = stopTarget }
        if self.stopping != stopping { self.stopping = stopping }
        if self.continueTarget != continueTarget { self.continueTarget = continueTarget }
        if self.promptPresentation != promptPresentation { self.promptPresentation = promptPresentation }
        if self.queueTarget != queueTarget { self.queueTarget = queueTarget }
    }

    /// Publishes a transcript a frame changed. A transcript with a new epoch is another conversation, so the activity rails' fold choices start over.
    public func publishTranscript(_ messages: AgentTranscriptMessages, epoch: UInt32, truncated: Bool) {
        if epoch != transcriptEpoch {
            railChoicesByID.removeAll()
            lastRailToggleGen = nil
            lastScrollGen = nil
            pendingRailToggleEntryID = 0
            pendingScrollCommand = nil
        }
        self.messages = messages
        transcriptEpoch = epoch
        transcriptTruncated = truncated
        transcriptRevision &+= 1
    }

    public func hide() {
        visible = false
        railChoicesByID.removeAll()
        setTranscriptFocus(entryID: 0, blockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 0, scrollGen: 0)
        lastRailToggleGen = nil
        lastScrollGen = nil
        pendingRailToggleEntryID = 0
        pendingScrollCommand = nil
        setTitle("")
        setWorkingFolder(nil)
        setSendErrorRecovery(nil)
        setDraftAttachmentItems([])
        setContextUsage(nil)
        setModelRouting(nil)
        setPendingModelChange("")
        setThinkingOptions([])
        setPaneLabel(.none)
        setPaneTarget(nil)
        setReplyChrome(nil)
        placeConversation(nil)
        promptFocused = false
        lifecycle = .conversation
        draftAttachmentCount = 0
        draftAttachmentOffer = 0
        question = nil
        stopTarget = nil
        stopping = false
        continueTarget = nil
        promptPresentation = 0
        queueTarget = nil
        composerHints = []
        lastFocusedComposerIsVim = nil
        // The core empties the main transcript with a hidden chat and the frame publishes that too; a preview has only this.
        publishTranscript(.empty, epoch: 0, truncated: false)
    }
}
