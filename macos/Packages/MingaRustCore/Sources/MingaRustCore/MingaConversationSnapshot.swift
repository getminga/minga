import CMingaMacosCore
import Foundation

/// The agent conversation one published frame left, read from the shared Rust core: a clone of the committed conversation that shares its chat, transcript messages and peek token, so later frames never change it. Take it with `MingaCoreSession.chromeSnapshot()` at the same settlement, so the chat and the chrome come from one frame.
///
/// `chat` copies the committed `gui_agent_chat` into Swift values through the core's indexed accessors; `hasSameChat(as:)` says whether this snapshot holds the very chat `previous` holds, so no frame between them sent the chat again and the shell need not apply it. Keep the previous snapshot alive while comparing: identity is the shared chat's address, which only a live snapshot pins. The transcript and the subagent peek's transcript live in the same snapshot and are read the same way.
public final class MingaConversationSnapshot: @unchecked Sendable {
    // The Rust value behind `handle` is immutable and `Sync`; nothing writes through it.
    let handle: OpaquePointer

    init?(_ handle: OpaquePointer?) {
        guard let handle else { return nil }
        self.handle = handle
    }

    deinit {
        minga_conversation_snapshot_free(handle)
    }

    /// The committed chat. A hidden chat has `visible` false and every other field at its default.
    public var chat: MingaAgentChat {
        var raw = CMingaMacosCore.MingaAgentChat()
        guard minga_conversation_snapshot_chat(handle, &raw) else { return .hidden }
        let hints = (0..<raw.composer_hint_count).compactMap { index -> MingaAgentChatPair? in
            var pair = CMingaMacosCore.MingaAgentChatPair()
            guard minga_conversation_snapshot_chat_composer_hint(handle, index, &pair) else { return nil }
            return MingaAgentChatPair(pair, first: MingaText.string, second: MingaText.string)
        }
        let thinkingOptions = (0..<raw.thinking_option_count).compactMap { index -> MingaAgentChatPair? in
            var pair = CMingaMacosCore.MingaAgentChatPair()
            guard minga_conversation_snapshot_chat_thinking_option(handle, index, &pair) else { return nil }
            // The level is an identity the shell matches against the chat's thinking level; the label is display text.
            return MingaAgentChatPair(pair, first: MingaText.string, second: MingaText.display)
        }
        let draftAttachmentItems = (0..<raw.draft_attachment_item_count).compactMap { index -> MingaDraftAttachmentItem? in
            var item = CMingaMacosCore.MingaDraftAttachmentItem()
            guard minga_conversation_snapshot_chat_draft_attachment_item(handle, index, &item) else { return nil }
            return MingaDraftAttachmentItem(
                rowID: item.row_id,
                kind: item.kind,
                label: MingaText.display(item.label),
                byteSize: item.byte_size
            )
        }
        var usage = CMingaMacosCore.MingaAgentChatPair()
        return MingaAgentChat(
            visible: raw.visible, status: raw.status, model: MingaText.display(raw.model),
            thinkingLevel: MingaText.string(raw.thinking_level), prompt: MingaText.display(raw.prompt),
            promptLineCount: raw.prompt_line_count, promptCursorLine: raw.prompt_cursor_line,
            promptCursorCol: raw.prompt_cursor_col, promptVimMode: raw.prompt_vim_mode,
            promptVisibleRows: raw.prompt_visible_rows, inputFocused: raw.input_focused,
            completion: completion, draftAttachmentCount: raw.draft_attachment_count,
            draftAttachmentOffer: raw.draft_attachment_offer, question: question,
            stopTarget: turnTarget(minga_conversation_snapshot_chat_stop_target),
            promptPresentation: raw.prompt_presentation,
            queueTarget: turnTarget(minga_conversation_snapshot_chat_queue_target),
            lifecycle: lifecycle, composerHints: hints,
            continueTarget: turnTarget(minga_conversation_snapshot_chat_continue_target),
            title: MingaText.display(raw.title),
            contextUsage: minga_conversation_snapshot_chat_context_usage(handle, &usage)
                ? MingaAgentChatPair(usage, first: MingaText.display, second: MingaText.display) : nil,
            pendingModelChange: MingaText.display(raw.pending_model_change), thinkingOptions: thinkingOptions,
            paneLabel: raw.pane_label, modelPill: MingaText.display(raw.model_pill),
            stopKeyHint: MingaText.display(raw.stop_key_hint),
            sessionStartedAtUnixMs: raw.session_started_at_unix_ms,
            replyReviewKey: MingaText.display(raw.reply_review_key),
            focusedEntryID: raw.focused_entry_id,
            focusedBlockIndex: raw.focused_block_index,
            railToggleEntryID: raw.rail_toggle_entry_id,
            railToggleGen: raw.rail_toggle_gen,
            scrollCmd: raw.scroll_cmd,
            scrollGen: raw.scroll_gen,
            stopping: raw.stopping,
            workingFolder: workingFolder,
            sendErrorRecovery: sendErrorRecovery,
            modelRouting: modelRouting,
            draftAttachmentItems: draftAttachmentItems
        )
    }

    /// Whether this snapshot holds the very chat `previous` holds, so no frame between them sent `gui_agent_chat` again (even unchanged). `nil` stands for a fresh session's conversation, whose chat is hidden: a hidden chat is the same as it.
    public func hasSameChat(as previous: MingaConversationSnapshot?) -> Bool {
        minga_conversation_snapshot_same_chat(handle, previous?.handle)
    }

    private var completion: MingaAgentChatCompletion? {
        var raw = CMingaMacosCore.MingaAgentChatCompletion()
        guard minga_conversation_snapshot_chat_completion(handle, &raw) else { return nil }
        let candidates = (0..<raw.candidate_count).compactMap { index -> MingaAgentChatCompletion.Candidate? in
            var candidate = CMingaMacosCore.MingaAgentChatCompletionCandidate()
            guard minga_conversation_snapshot_chat_completion_candidate(handle, index, &candidate) else { return nil }
            return MingaAgentChatCompletion.Candidate(
                name: MingaText.display(candidate.name), detail: MingaText.display(candidate.detail),
                id: MingaText.string(candidate.id), tag: MingaText.display(candidate.tag),
                group: MingaText.display(candidate.group),
                matches: MingaText.positions(candidate.matches, candidate.match_count)
            )
        }
        return MingaAgentChatCompletion(
            kind: raw.kind, selected: raw.selected, anchorLine: raw.anchor_line, anchorCol: raw.anchor_col,
            candidates: candidates, note: MingaText.display(raw.note)
        )
    }

    private var question: MingaAgentQuestion? {
        var raw = CMingaMacosCore.MingaAgentQuestion()
        guard minga_conversation_snapshot_chat_question(handle, &raw) else { return nil }
        let steps = (0..<raw.step_count).compactMap { index -> MingaAgentQuestion.Step? in
            var step = CMingaMacosCore.MingaAgentQuestionStep()
            guard minga_conversation_snapshot_chat_question_step(handle, index, &step) else { return nil }
            return MingaAgentQuestion.Step(header: MingaText.string(step.header), answered: step.answered)
        }
        let options = (0..<raw.option_count).compactMap { index -> MingaAgentQuestion.Option? in
            var option = CMingaMacosCore.MingaAgentQuestionOption()
            guard minga_conversation_snapshot_chat_question_option(handle, index, &option) else { return nil }
            return MingaAgentQuestion.Option(
                label: MingaText.string(option.label), description: MingaText.string(option.description),
                recommended: option.recommended, checked: option.checked
            )
        }
        return MingaAgentQuestion(
            offer: raw.offer, focused: raw.focused, step: raw.step, steps: steps, prompt: MingaText.string(raw.prompt),
            multiSelect: raw.multi_select, options: options, highlight: raw.highlight, typed: MingaText.string(raw.typed),
            editing: raw.editing, cursor: raw.cursor, submitLabel: MingaText.string(raw.submit_label),
            queueNote: MingaText.string(raw.queue_note)
        )
    }

    private var workingFolder: MingaAgentWorkingFolder? {
        var raw = CMingaMacosCore.MingaAgentWorkingFolder()
        guard minga_conversation_snapshot_chat_working_folder(handle, &raw) else { return nil }
        return MingaAgentWorkingFolder(
            kind: raw.kind,
            label: MingaText.display(raw.label),
            path: MingaText.display(raw.path),
            detail: MingaText.display(raw.detail),
            canMove: raw.can_move,
            remoteHost: MingaText.display(raw.remote_host),
            remoteStatus: raw.remote_status
        )
    }

    private var sendErrorRecovery: MingaAgentSendErrorRecovery? {
        var raw = CMingaMacosCore.MingaAgentSendErrorRecovery()
        guard minga_conversation_snapshot_chat_send_error_recovery(handle, &raw) else { return nil }
        return MingaAgentSendErrorRecovery(
            messageID: raw.message_id,
            offer: raw.offer,
            kind: raw.kind,
            actionLabel: MingaText.display(raw.action_label),
            pending: raw.pending
        )
    }

    private var modelRouting: MingaAgentModelRouting? {
        var raw = CMingaMacosCore.MingaAgentModelRouting()
        guard minga_conversation_snapshot_chat_model_routing(handle, &raw) else { return nil }
        return MingaAgentModelRouting(
            routeLabel: MingaText.display(raw.route_label),
            credentialProfile: MingaText.display(raw.credential_profile),
            capabilitiesLabel: MingaText.display(raw.capabilities_label),
            contextPressurePercent: raw.context_pressure_percent <= 100 ? raw.context_pressure_percent : nil,
            contextPressureHigh: raw.context_pressure_high,
            sessionDetailsHint: MingaText.display(raw.session_details_hint)
        )
    }

    private var lifecycle: MingaAgentChatLifecycle? {
        var raw = CMingaMacosCore.MingaAgentChatLifecycle()
        guard minga_conversation_snapshot_chat_lifecycle(handle, &raw) else { return nil }
        return MingaAgentChatLifecycle(
            kind: raw.kind, reason: MingaText.string(raw.reason), remedy: raw.remedy,
            actionLabel: MingaText.string(raw.action_label), keyHint: MingaText.string(raw.key_hint),
            headline: MingaText.string(raw.headline), note: MingaText.string(raw.note)
        )
    }

    private func turnTarget(
        _ read: (OpaquePointer?, UnsafeMutablePointer<CMingaMacosCore.MingaAgentTurnTarget>) -> Bool
    ) -> MingaAgentTurnTarget? {
        var raw = CMingaMacosCore.MingaAgentTurnTarget()
        guard read(handle, &raw) else { return nil }
        return MingaAgentTurnTarget(
            sessionID: MingaText.string(raw.session_id), requestID: MingaText.string(raw.request_id), sequence: raw.sequence
        )
    }
}

/// The committed agent chat (`gui_agent_chat`, 0x78), as the core read it. `status` is the agent status byte and `promptVimMode` the mode byte, both as sent. `paneLabel` is 0 when the chat sent no pane label, 1 unfocused, 2 focused.
public struct MingaAgentChat: Sendable, Equatable {
    public let visible: Bool
    public let status: UInt8
    public let model: String
    public let thinkingLevel: String
    public let prompt: String
    public let promptLineCount: UInt8
    public let promptCursorLine: UInt16
    public let promptCursorCol: UInt16
    public let promptVimMode: UInt8
    public let promptVisibleRows: UInt8
    public let inputFocused: Bool
    public let completion: MingaAgentChatCompletion?
    public let draftAttachmentCount: UInt8
    public let draftAttachmentOffer: UInt64
    public let question: MingaAgentQuestion?
    public let stopTarget: MingaAgentTurnTarget?
    public let promptPresentation: UInt64
    public let queueTarget: MingaAgentTurnTarget?
    public let lifecycle: MingaAgentChatLifecycle?
    /// Each hint's keys, then what they do.
    public let composerHints: [MingaAgentChatPair]
    public let continueTarget: MingaAgentTurnTarget?
    public let title: String
    /// The label, then the detail.
    public let contextUsage: MingaAgentChatPair?
    public let pendingModelChange: String
    /// Each option's level, then its label.
    public let thinkingOptions: [MingaAgentChatPair]
    public let paneLabel: UInt8
    public let modelPill: String
    /// The Stop shortcut the keyboard scope advertises, empty for none. It names a shortcut only while `stopTarget` is set.
    public let stopKeyHint: String
    /// The live conversation split's clock anchor in Unix milliseconds, 0 for none (section 0x19).
    public let sessionStartedAtUnixMs: UInt64
    /// The active Review shortcut, empty when no shortcut reaches Review (section 0x19). Display text: the shell shows it and never sends it back.
    public let replyReviewKey: String
    /// Stable entry id holding transcript keyboard focus; 0 for none (section 0x1B).
    public let focusedEntryID: UInt32
    /// Focused fenced code block index (-1 for whole entry or activity rail; section 0x1B).
    public let focusedBlockIndex: Int32
    /// Entry id of the activity rail targeted by the one-shot toggle signal; 0 for none (section 0x1B).
    public let railToggleEntryID: UInt32
    /// Monotonic generation of the one-shot activity rail toggle signal; 0 for none (section 0x1B).
    public let railToggleGen: UInt32
    /// One-shot transcript scroll command (0 none, 1 page_down, 2 page_up, 3 bottom, 4 top; section 0x1B).
    public let scrollCmd: UInt8
    /// Monotonic generation of the one-shot transcript scroll command; 0 for none (section 0x1B).
    public let scrollGen: UInt32
    /// Whether an in-flight stop request for the displayed turn is awaiting settlement (section 0x1E).
    public let stopping: Bool
    /// Persistent working-folder and remote-host attribution for the open chat's composer badge (section 0x1C).
    public let workingFolder: MingaAgentWorkingFolder?
    /// Optional inline recovery action attached to a `gui_agent_transcript` error row (section 0x1D).
    public let sendErrorRecovery: MingaAgentSendErrorRecovery?
    /// Secret-free active model route, credential profile, capabilities, context pressure, and session details key hint (section 0x1F).
    public let modelRouting: MingaAgentModelRouting?
    /// Retained draft text-snapshot items shown as chips with filename and Remove action (section 0x20).
    public let draftAttachmentItems: [MingaDraftAttachmentItem]

    /// The chat a fresh session starts with.
    static let hidden = MingaAgentChat(
        visible: false, status: 0, model: "", thinkingLevel: "", prompt: "", promptLineCount: 1, promptCursorLine: 0,
        promptCursorCol: 0, promptVimMode: 0, promptVisibleRows: 1, inputFocused: false, completion: nil,
        draftAttachmentCount: 0, draftAttachmentOffer: 0, question: nil, stopTarget: nil, promptPresentation: 0,
        queueTarget: nil, lifecycle: nil, composerHints: [], continueTarget: nil, title: "", contextUsage: nil,
        pendingModelChange: "", thinkingOptions: [], paneLabel: 0, modelPill: "", stopKeyHint: "",
        sessionStartedAtUnixMs: 0, replyReviewKey: "",
        focusedEntryID: 0, focusedBlockIndex: -1, railToggleEntryID: 0, railToggleGen: 0, scrollCmd: 0, scrollGen: 0,
        stopping: false,
        workingFolder: nil,
        sendErrorRecovery: nil,
        modelRouting: nil,
        draftAttachmentItems: []
    )
}

/// One retained draft text-snapshot item shown as a chip with filename and Remove action (section 0x20).
public struct MingaDraftAttachmentItem: Sendable, Equatable, Identifiable {
    public let rowID: UInt64
    public let kind: UInt8
    public let label: String
    public let byteSize: UInt32

    public var id: UInt64 { rowID }

    public init(rowID: UInt64, kind: UInt8, label: String, byteSize: UInt32) {
        self.rowID = rowID
        self.kind = kind
        self.label = label
        self.byteSize = byteSize
    }
}

/// Secret-free active model route, credential profile, capabilities, context pressure, and session details key hint (section 0x1F).
public struct MingaAgentModelRouting: Sendable, Equatable {
    public let routeLabel: String
    public let credentialProfile: String
    public let capabilitiesLabel: String
    public let contextPressurePercent: UInt8?
    public let contextPressureHigh: Bool
    public let sessionDetailsHint: String

    public init(
        routeLabel: String,
        credentialProfile: String,
        capabilitiesLabel: String,
        contextPressurePercent: UInt8?,
        contextPressureHigh: Bool,
        sessionDetailsHint: String
    ) {
        self.routeLabel = routeLabel
        self.credentialProfile = credentialProfile
        self.capabilitiesLabel = capabilitiesLabel
        self.contextPressurePercent = contextPressurePercent
        self.contextPressureHigh = contextPressureHigh
        self.sessionDetailsHint = sessionDetailsHint
    }
}

/// Optional inline recovery action attached to a `gui_agent_transcript` error row (section 0x1D).
public struct MingaAgentSendErrorRecovery: Sendable, Equatable {
    public let messageID: UInt32
    public let offer: UInt64
    public let kind: UInt8
    public let actionLabel: String
    public let pending: Bool

    public init(messageID: UInt32, offer: UInt64, kind: UInt8, actionLabel: String, pending: Bool) {
        self.messageID = messageID
        self.offer = offer
        self.kind = kind
        self.actionLabel = actionLabel
        self.pending = pending
    }
}

/// Persistent working-folder and remote-host attribution for the open chat's composer badge (section 0x1C).
public struct MingaAgentWorkingFolder: Sendable, Equatable {
    public let kind: UInt8
    public let label: String
    public let path: String
    public let detail: String
    public let canMove: Bool
    public let remoteHost: String
    public let remoteStatus: UInt8

    public init(kind: UInt8, label: String, path: String, detail: String, canMove: Bool, remoteHost: String, remoteStatus: UInt8) {
        self.kind = kind
        self.label = label
        self.path = path
        self.detail = detail
        self.canMove = canMove
        self.remoteHost = remoteHost
        self.remoteStatus = remoteStatus
    }
}

/// The prompt's completion popup. `kind` is the wire byte: 0 an `@` mention, 1 a slash command.
public struct MingaAgentChatCompletion: Sendable, Equatable {
    public struct Candidate: Sendable, Equatable {
        public let name: String
        public let detail: String
        public let id: String
        public let tag: String
        public let group: String
        /// Grapheme indices of `name` the typed letters matched.
        public let matches: [UInt16]
    }

    public let kind: UInt8
    public let selected: UInt8
    public let anchorLine: UInt16
    public let anchorCol: UInt16
    public let candidates: [Candidate]
    public let note: String
}

/// The pending question card.
public struct MingaAgentQuestion: Sendable, Equatable {
    public struct Step: Sendable, Equatable {
        public let header: String
        public let answered: Bool
    }

    public struct Option: Sendable, Equatable {
        public let label: String
        public let description: String
        public let recommended: Bool
        public let checked: Bool
    }

    public let offer: UInt64
    public let focused: Bool
    public let step: UInt8
    public let steps: [Step]
    public let prompt: String
    public let multiSelect: Bool
    public let options: [Option]
    public let highlight: UInt8
    public let typed: String
    public let editing: Bool
    public let cursor: UInt16
    public let submitLabel: String
    public let queueNote: String
}

/// The turn a Stop, Continue or queue control names. `sequence` is the queue position, 0 for Stop and Continue.
public struct MingaAgentTurnTarget: Sendable, Equatable {
    public let sessionID: String
    public let requestID: String
    public let sequence: UInt64
}

/// What the chat shows instead of a live conversation. `kind` is the wire byte (1 starting, 2 failed, 3 unavailable) and `remedy` the wire byte (0 none, 1 retry, 2 set up a provider).
public struct MingaAgentChatLifecycle: Sendable, Equatable {
    public let kind: UInt8
    public let reason: String
    public let remedy: UInt8
    public let actionLabel: String
    public let keyHint: String
    public let headline: String
    public let note: String
}

/// Two strings the BEAM authored side by side.
public struct MingaAgentChatPair: Sendable, Equatable {
    public let first: String
    public let second: String

    init(
        _ raw: CMingaMacosCore.MingaAgentChatPair,
        first readFirst: (CMingaMacosCore.MingaBytes) -> String,
        second readSecond: (CMingaMacosCore.MingaBytes) -> String
    ) {
        first = readFirst(raw.first)
        second = readSecond(raw.second)
    }

    public init(first: String, second: String) {
        self.first = first
        self.second = second
    }
}

/// The window a split conversation's header focuses (`gui_agent_chat` section 0x18).
public struct MingaAgentPaneTarget: Sendable, Equatable {
    public let windowID: UInt16
    public let generation: UInt64
}

extension MingaChromeSnapshot {
    /// The pane target of the last `gui_agent_chat` since the last keyframe, or `nil` when that chat was hidden or named none. It belongs to the command that set the conversation snapshot's chat, so read it when that chat changed.
    public var agentPaneTarget: MingaAgentPaneTarget? {
        var raw = CMingaMacosCore.MingaAgentPaneTarget()
        guard minga_chrome_snapshot_agent_pane_target(handle, &raw) else { return nil }
        return MingaAgentPaneTarget(windowID: raw.window_id, generation: raw.generation)
    }
}
