/// Native agent chat view replacing the cell-grid rendered agent panel.
///
/// Renders conversation messages with proper visual hierarchy:
/// user prompts in distinct bubbles, assistant responses with markdown-style
/// formatting, tool calls as collapsible cards, thinking blocks as muted
/// expandable sections, and a prompt input area at the bottom.

import os
import SwiftUI
import MingaProtocol
import Synchronization

private let agentChatLog = Logger(subsystem: PortLogger.subsystem, category: "AgentChat")

/// Test hook that records each evaluation of the conversation list body.
/// Production leaves it nil; tests install it to prove which state changes
/// re-evaluate the conversation.
struct AgentConversationListEvaluationProbe: Sendable {
    let record: @MainActor @Sendable () -> Void
}

private struct AgentConversationListEvaluationProbeKey: EnvironmentKey {
    static let defaultValue: AgentConversationListEvaluationProbe? = nil
}

private struct AgentConversationReferenceNowKey: EnvironmentKey {
    static let defaultValue: Date? = nil
}

extension EnvironmentValues {
    var agentConversationListEvaluationProbe: AgentConversationListEvaluationProbe? {
        get { self[AgentConversationListEvaluationProbeKey.self] }
        set { self[AgentConversationListEvaluationProbeKey.self] = newValue }
    }

    var agentConversationReferenceNow: Date? {
        get { self[AgentConversationReferenceNowKey.self] }
        set { self[AgentConversationReferenceNowKey.self] = newValue }
    }
}

/// Folded token usage and reported cost attached to the closing segment of a Minga reply.
struct AgentTurnUsage: Sendable, Equatable {
    let input: UInt32
    let output: UInt32
    let cacheRead: UInt32
    let cacheWrite: UInt32
    let costMicros: UInt32

    func adding(_ other: AgentTurnUsage) -> AgentTurnUsage {
        AgentTurnUsage(
            input: Self.saturatingAdd(input, other.input),
            output: Self.saturatingAdd(output, other.output),
            cacheRead: Self.saturatingAdd(cacheRead, other.cacheRead),
            cacheWrite: Self.saturatingAdd(cacheWrite, other.cacheWrite),
            costMicros: Self.saturatingAdd(costMicros, other.costMicros)
        )
    }

    private static func saturatingAdd(_ lhs: UInt32, _ rhs: UInt32) -> UInt32 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt32.max : sum
    }
}

/// Pure formatting and gap-detection rules for conversation relative-time dividers and hover metadata.
enum AgentConversationTime {
    static let gapThresholdMs: UInt64 = ConversationMetrics.timeGapThresholdMs
    static let secondsPerMinute: TimeInterval = 60

    static func shouldInsertDivider(
        previousUnixMs: UInt64,
        currentUnixMs: UInt64,
        calendar: Calendar = .current
    ) -> Bool {
        guard previousUnixMs > 0, currentUnixMs > previousUnixMs else { return false }
        if currentUnixMs - previousUnixMs > gapThresholdMs {
            return true
        }
        let prevDate = Date(timeIntervalSince1970: Double(previousUnixMs) / 1_000)
        let currDate = Date(timeIntervalSince1970: Double(currentUnixMs) / 1_000)
        return !calendar.isDate(prevDate, inSameDayAs: currDate)
    }

    private struct MonthDayFormatterKey: Hashable, Sendable {
        let calendarIdentifier: Calendar.Identifier
        let timeZoneIdentifier: String
        let localeIdentifier: String
    }

    private static let monthDayFormatters = Mutex<[MonthDayFormatterKey: DateFormatter]>([:])

    static func relativeLabel(
        for date: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let elapsedSeconds = now.timeIntervalSince(date)
        if elapsedSeconds < secondsPerMinute {
            return "Just now"
        }
        if calendar.isDate(date, inSameDayAs: now) {
            let minutes = Int(elapsedSeconds / secondsPerMinute)
            if minutes < 60 {
                return "\(minutes)m ago"
            }
            let hours = Int(elapsedSeconds / 3_600)
            return "\(hours)h ago"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday, \(exactLocalTime(for: date, calendar: calendar, locale: locale))"
        }
        let key = MonthDayFormatterKey(
            calendarIdentifier: calendar.identifier,
            timeZoneIdentifier: calendar.timeZone.identifier,
            localeIdentifier: locale.identifier
        )
        return monthDayFormatters.withLock { cache in
            let formatter: DateFormatter
            if let existing = cache[key] {
                formatter = existing
            } else {
                let created = DateFormatter()
                created.calendar = calendar
                created.timeZone = calendar.timeZone
                created.locale = locale
                created.dateFormat = "MMM d"
                cache[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
    }

    static func exactLocalTime(
        for date: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let hour24 = components.hour ?? 0
        let minute = components.minute ?? 0
        let isPM = hour24 >= 12
        let remainder = hour24 % 12
        let hour12 = remainder == 0 ? 12 : remainder
        let minuteText = minute < 10 ? "0\(minute)" : "\(minute)"
        return "\(hour12):\(minuteText) \(isPM ? "PM" : "AM")"
    }

    static func reportedCost(_ micros: UInt32) -> String {
        let dollars = micros / 1_000_000
        var fraction = micros % 1_000_000
        var places: Int32 = 6
        while places > 2 && fraction.isMultiple(of: 10) {
            fraction /= 10
            places -= 1
        }
        return String(format: "$%u.%0*u", dollars, places, fraction)
    }

    static func formattedTokenCount(_ count: UInt32) -> String {
        let digits = Array(String(count))
        var out = ""
        out.reserveCapacity(digits.count + digits.count / 3)
        for (index, ch) in digits.enumerated() {
            if index > 0 && (digits.count - index).isMultiple(of: 3) {
                out.append(",")
            }
            out.append(ch)
        }
        return out
    }

    static func hoverMetadataParts(
        occurredAtUnixMs: UInt64,
        usage: AgentTurnUsage?,
        turnNumber: UInt32 = 0,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> [String] {
        var parts: [String] = []
        if turnNumber > 0 {
            parts.append("Turn \(turnNumber)")
        }
        if occurredAtUnixMs > 0 {
            let date = Date(timeIntervalSince1970: Double(occurredAtUnixMs) / 1_000)
            parts.append(exactLocalTime(for: date, calendar: calendar, locale: locale))
        }
        if let usage {
            parts.append("↑ \(formattedTokenCount(usage.input)) ↓ \(formattedTokenCount(usage.output))")
            if usage.costMicros > 0 {
                parts.append(reportedCost(usage.costMicros))
            }
        }
        return parts
    }
}

extension View {
    /// Centers conversation layers in a shared `760 pt` reading column in wide windows,
    /// and expands to full width minus `16 pt` side insets in narrow splits.
    func conversationColumn(inset: CGFloat = ConversationMetrics.outerInset) -> some View {
        self
            .frame(maxWidth: ConversationMetrics.readingMaxWidth, alignment: .leading)
            .padding(.horizontal, inset)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}

public struct AgentChatView: View {
    public enum Action: Equatable, Sendable {
        case toolApproval(AgentApprovalCard.Action)
        case executeCommand(name: String)
        case agentToolToggle(messageID: UInt32)
        case agentReadRetainedOutput(messageID: UInt32, offer: Wire.RetainedOutputOffer)
        case agentOpenTranscriptSource(messageID: UInt32, offer: Wire.TranscriptSourceOffer)
        case agentFolderRecovery(messageID: UInt32, offer: Wire.FolderRecoveryOffer)
        case composerSubmit(generation: UInt64, offer: UInt64)
        case composerQueue(generation: UInt64, offer: UInt64, followUp: Bool, target: AgentQueueTarget)
        case queue(AgentQueueRequest)
        case subagentPeek(Wire.SubagentPeek.Action, windowID: UInt16, displayed: String, target: String, row: UInt32, column: UInt32)
        case question(AgentQuestionRequest)
        case stopTurn(AgentStopTarget)
        case reviewChanges(AgentPaneTarget)
        case continueTurn(AgentStopTarget)
        /// Runs the remedy a failed start offers, as sent by the BEAM.
        case startRemedy(AgentStartRemedy.Kind)
        case activateRemote(offer: UInt64)
        case sendErrorRecovery(offer: UInt64, messageID: UInt32, kind: AgentSendErrorRecovery.Kind)
        case chatScrolledAwayFromBottom
        case chatReturnedToBottom
        case chatVisibleAnchor(epoch: UInt32, entryID: UInt32, blockIndex: Int32)
        /// Accepts the composer completion row the BEAM named with this id, as Enter does.
        case acceptPromptCompletion(id: String)
        /// Opens a stored image copy from a sent transcript message (`surface = 0`) or queued row (`surface = 1`) (#5299).
        case openMessageImage(surface: UInt8, messageID: UInt64, sha256: String)
        /// Triggers an action on the session Changes control (`:edit_timeline` structured list).
        case editTimelineAction(offer: UInt64, actionID: String, rowID: UInt64)
        /// Removes one retained draft text snapshot via singleton `surface_id = 201`.
        case removeDraftSnapshot(offer: UInt64, rowID: UInt64)
    }

    public init(
        state: AgentChatState, queueState: AgentQueueState? = nil, peekState: SubagentPeekState? = nil,
        dropState: ConversationDropState? = nil,
        assetThumbnailCache: AssetThumbnailCache? = nil,
        editTimelineListState: StructuredListState? = nil,
        isInsertMode: Bool, sendAction: ViewActionHandler<Action>?
    ) {
        self.state = state
        self.queueState = queueState
        self.peekState = peekState
        self.dropState = dropState
        self.assetThumbnailCache = assetThumbnailCache
        self.editTimelineListState = editTimelineListState
        self.isInsertMode = isInsertMode
        self.sendAction = sendAction
    }
    public let state: AgentChatState
    private let queueState: AgentQueueState?

    /// Shared header wording for a non-live thinking entry across the standalone thinking block and the activity rail.
    nonisolated static func foldedThoughtLabel(durationMs: UInt32) -> String {
        switch durationMs {
        case 0:
            return "Thought"
        case 1..<1_000:
            return "Thought for <1 s"
        default:
            return "Thought for \(durationMs / 1_000) s"
        }
    }
    private let peekState: SubagentPeekState?
    /// Drag feedback over the conversation, drawn on top of it.
    private let dropState: ConversationDropState?
    /// Shared in-memory thumbnail cache and per-message image spans (#5298, #5299).
    private let assetThumbnailCache: AssetThumbnailCache?
    /// Session file changes surfaced directly inside the composer control rail (`:edit_timeline`).
    private let editTimelineListState: StructuredListState?
    @Environment(\.themeColors) private var theme

    public let isInsertMode: Bool
    public let sendAction: ViewActionHandler<Action>?

    @State private var availableHeight: CGFloat = 0
    @State private var paneWidth: CGFloat = 0
    @State private var questionHeight: CGFloat = 0
    @State private var composerHeight: CGFloat = 0

    private var maxPopoverWidth: CGFloat? {
        guard paneWidth > 0 else { return nil }
        return max(Spacing.panel, paneWidth - (Spacing.xl + Spacing.xl))
    }

    public var body: some View {
        let queue = state.lifecycle == .conversation ? queueState?.snapshot : nil
        // No header inside AgentChatView: beside another window the shared 32 pt split header rail sits above this
        // view (`SplitPaneHeaderView`), and a conversation that fills the window needs none. Its controls are at the composer's foot.
        VStack(spacing: 0) {
            if state.lifecycle != .conversation {
                lifecycleNoticeView
            }
            AgentConversationList(
                state: state,
                sendAction: state.lifecycle == .conversation ? sendAction : nil,
                peekState: peekState,
                assetThumbnailCache: assetThumbnailCache
            )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { Color.clear.anatomyPart("conversation.transcript").accessibilityHidden(true).allowsHitTesting(false) }

            if let queue {
                // Leave the composer its own allocation, then share the rest with the transcript.
                let spareHeight = max(0, availableHeight - questionHeight - composerHeight)
                AgentQueueView(
                    queue: queue, maximumHeight: min(260, spareHeight * 0.55),
                    assetThumbnailCache: assetThumbnailCache,
                    onOpenImage: { messageID, sha256 in
                        _ = sendAction?(.openMessageImage(surface: MessageImageSurface.queue.rawValue, messageID: messageID, sha256: sha256))
                    },
                    sendAction: childAction { .queue($0) }
                )
                .id(queue.origin)
                .layoutPriority(1)
            }

            if state.lifecycle == .conversation, let question = state.question {
                AgentQuestionCard(
                    question: question,
                    sendAction: childAction { .question($0) }
                )
                .id(question.offer)
                .layoutPriority(2)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { questionHeight = $0 }
                .onDisappear { questionHeight = 0 }
            }

            // Prompt (completion popup + input capsule)
            if state.lifecycle == .conversation || state.promptVisibleRows > 0 {
                AgentPromptView(state: state, editTimelineListState: editTimelineListState, isInsertMode: isInsertMode, sendAction: childAction { action in
                    switch action {
                    case .submit(let generation, let offer): .composerSubmit(generation: generation, offer: offer)
                    case .queue(let generation, let offer, let followUp, let target): .composerQueue(generation: generation, offer: offer, followUp: followUp, target: target)
                    case .abort(let target): .stopTurn(target)
                    case .resume(let target): .continueTurn(target)
                    case .attachFiles: .executeCommand(name: "agent_attach_files")
                    case .attachments: .executeCommand(name: "agent_draft_attachments")
                    case .removeDraftSnapshot(let offer, let rowID): .removeDraftSnapshot(offer: offer, rowID: rowID)
                    case .executeCommand(let name): .executeCommand(name: name)
                    case .acceptCompletion(let id): .acceptPromptCompletion(id: id)
                    case .editTimelineAction(let offer, let actionID, let rowID): .editTimelineAction(offer: offer, actionID: actionID, rowID: rowID)
                    }
                }, maximumHeight: max(0, availableHeight))
                .layoutPriority(state.question != nil ? 3 : (queue == nil ? 0 : 2))
                .background { Color.clear.anatomyPart("conversation.composer").accessibilityHidden(true).allowsHitTesting(false) }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
            } else if let folder = state.workingFolder {
                HStack(spacing: Spacing.sm) {
                    AgentWorkingFolderBadge(
                        state: state,
                        folder: folder,
                        maxPopoverWidth: maxPopoverWidth,
                        onMoveToProject: sendAction.map { send in
                            { send(.executeCommand(name: "agent_move_to_project")) }
                        }
                    )
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.sm)
                .frame(maxWidth: ConversationMetrics.readingMaxWidth, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Color.clear.anatomyPart("conversation.pane").accessibilityHidden(true).allowsHitTesting(false) }
        .overlay {
            if let dropState {
                ConversationDropOverlay(state: dropState, composerHeight: composerHeight)
            }
        }
        .backgroundPreferenceValue(AgentPromptApertureKey.self) { aperture in
            GeometryReader { geometry in
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geometry.size))
                    if !aperture.isEmpty { path.addRect(aperture) }
                }
                .fill(theme.agentPanelBg, style: FillStyle(eoFill: true))
            }
            .allowsHitTesting(false)
        }
        .coordinateSpace(name: "agentChat")
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            availableHeight = size.height
            paneWidth = size.width
        }
    }

    /// A non-conversation chat: a glyph, a headline, the BEAM's sentence about the cause, the one action it offers, and the draft note.
    /// The headline, action label, key hint and note are rendered exactly as sent; this view authors no notice copy.
    private var lifecycleNoticeView: some View {
        let disconnected = if case .disconnected = state.lifecycle { true } else { false }
        let card = RoundedRectangle(cornerRadius: Radius.md)
        return HStack(alignment: .firstTextBaseline, spacing: disconnected ? Spacing.lg : Spacing.md) {
            lifecycleGlyph
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(lifecycleCopy?.headline ?? "")
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.agentTextFg)
                if let reason = lifecycleReason, !reason.isEmpty {
                    Text(reason)
                        .font(Typography.font(.body))
                        .foregroundStyle(disconnected ? theme.agentTextFg : theme.agentSecondaryFg)
                }
                if let remedy = lifecycleRemedy {
                    HStack(spacing: Spacing.sm) {
                        Button {
                            sendAction?(remedy.action)
                        } label: {
                            HStack(spacing: Spacing.md) {
                                Text(remedy.label)
                                if disconnected && !remedy.keyHint.isEmpty {
                                    Text(remedy.keyHint).font(Typography.monospacedSmall)
                                }
                            }
                        }
                        .disabled(sendAction == nil)
                        .fixedSize()
                        if !disconnected && !remedy.keyHint.isEmpty {
                            Text(remedy.keyHint)
                                .font(Typography.monospacedSmall)
                                .foregroundStyle(theme.agentMutedFg)
                        }
                    }
                    .padding(.top, Spacing.xs)
                }
                if let note = lifecycleCopy?.note, !note.isEmpty {
                    Text(note)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.agentMutedFg)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(disconnected ? Spacing.xl : 0)
        .frame(maxWidth: disconnected ? 640 : nil, alignment: .leading)
        .background {
            if disconnected {
                card.fill(theme.roleColor(.surfaceBar))
                    .overlay(card.strokeBorder(theme.roleColor(.border).opacity(0.55), lineWidth: Spacing.pixel))
            }
        }
        .padding(.vertical, Spacing.lg)
        .conversationColumn()
        .accessibilityElement(children: .combine)
        .accessibilityActions {
            if let remedy = lifecycleRemedy, sendAction != nil {
                Button(remedy.label) { sendAction?(remedy.action) }
            }
        }
    }

    @ViewBuilder
    private var lifecycleGlyph: some View {
        switch state.lifecycle {
        case .starting:
            ProgressView()
                .controlSize(.small)
        case .disconnected:
            Image(systemName: "circle")
                .font(Typography.font(.emphasis))
                .foregroundStyle(theme.agentSecondaryFg)
                .accessibilityHidden(true)
        case .failed, .unavailable:
            Image(systemName: "exclamationmark.triangle")
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.agentStatusNeedsYou)
                .accessibilityHidden(true)
        case .conversation:
            EmptyView()
        }
    }

    private var lifecycleCopy: AgentLifecycleNotice? { state.lifecycle.notice }

    private var lifecycleReason: String? {
        if case .failed(let reason, _, _) = state.lifecycle { return reason }
        if case .disconnected(let reason, _, _, _) = state.lifecycle { return reason }
        return nil
    }

    private var lifecycleRemedy: (label: String, keyHint: String, action: Action)? {
        switch state.lifecycle {
        case .failed(_, let remedy?, _):
            (remedy.label, remedy.keyHint, .startRemedy(remedy.kind))
        case .disconnected(_, let label, let key, _) where state.promptPresentation != 0:
            (label, key, .activateRemote(offer: state.promptPresentation))
        default:
            nil
        }
    }

    private func childAction<ChildAction: Sendable>(_ translate: @escaping @Sendable (ChildAction) -> Action) -> ViewActionHandler<ChildAction>? {
        guard let sendAction else { return nil }
        return { action in sendAction(translate(action)) }
    }
}

/// The conversation transcript, the follow-output gating, and the Follow
/// output pill. Tool rows also read whether the displayed turn may be stopped.
struct AgentConversationList: View {
    let state: AgentChatState
    let sendAction: ViewActionHandler<AgentChatView.Action>?
    var peekState: SubagentPeekState? = nil
    var assetThumbnailCache: AssetThumbnailCache? = nil
    var followStreamingRevisions = false
    var kickoffPrompt: String? = nil

    private struct RailChoiceUpdate: Equatable {
        let transcriptRevision: UInt64
        let showWorkingTail: Bool
        let peekSteps: [Wire.SubagentPeek.Step]?
    }

    private struct ReportedAnchor: Equatable {
        let epoch: UInt32
        let entryID: UInt32
        let blockIndex: Int32
    }

    private struct NavigableItemFramesKey: PreferenceKey {
        static let defaultValue: [AgentTranscriptSegmentation.NavigableItemFrame] = []
        static func reduce(
            value: inout [AgentTranscriptSegmentation.NavigableItemFrame],
            nextValue: () -> [AgentTranscriptSegmentation.NavigableItemFrame]
        ) {
            value.append(contentsOf: nextValue())
        }
    }

    private static let bottomSentinelID = "agent-transcript-bottom-sentinel"

    private struct FollowTrigger: Equatable {
        let transcriptRevision: UInt64
        let messageCount: Int
    }

    /// Mutable scroll/layout bookkeeping that does not directly render UI, kept in a non-observable reference box so high-frequency geometry and preference callbacks never invalidate `AgentConversationList.body` while scrolling or streaming.
    @MainActor
    private final class ScrollBookkeeping {
        var activePromptLastMaxY: CGFloat?
        var scrollOffsetY: CGFloat = 0
        var scrollContentHeight: CGFloat = 0
        var transcriptViewportHeight: CGFloat = 0
        var lastScrollGeometry: TranscriptScrollGeometry?
        var navigableItemFrames: [AgentTranscriptSegmentation.NavigableItemFrame] = []
        var anchorDebounceTask: Task<Void, Never>?
        var lastReportedAnchor: ReportedAnchor?
        var scrollHandledFocusTarget: AgentTranscriptSegmentation.FocusedTranscriptTarget?
        var preFocusOffsetY: CGFloat?
        var preFocusAnchor: (entryID: UInt32, blockIndex: Int32)?
        var pendingInitialAnchorReport: Bool = false
        var jumpingToBottom: Bool = false
        var jumpSettleTask: Task<Void, Never>?
        var jumpingToPrompt: Bool = false
        var promptJumpSettleTask: Task<Void, Never>?
        var pendingFollowTask: Task<Void, Never>?
        var pendingFollowLastSegmentID: AgentTranscriptSegment.ID?
        var isUserScrolling: Bool = false
        var isRecoveringOvershoot: Bool = false
        var hoverGate = TranscriptHoverGate<AgentTranscriptSegment.ID>()
    }

    @Environment(\.themeColors) private var theme
    @Environment(\.editorFocusPolicy) private var editorFocusPolicy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionPaused) private var motionPaused
    @Environment(\.agentConversationListEvaluationProbe) private var evaluationProbe
    /// When true, auto-scroll is paused to let the user read earlier content.
    @State private var userHasScrolledUp: Bool = false
    @State private var position = ScrollPosition()
    @State private var activePromptScrolledPastTop: Bool = false
    @State private var hasMeasuredActivePrompt: Bool = false
    @State private var isTranscriptOverflowing: Bool = false
    @State private var hasScrolledPastStickyThreshold: Bool = false
    @State private var isScratchMoveFocused: Bool = false
    @State private var isErrorRecoveryFocused: Bool = false
    @State private var scrollBookkeeping = ScrollBookkeeping()
    @State private var hoveredUserID: AgentTranscriptSegment.ID?
    @State private var hoveredReplyGroupIDs: Set<AgentTranscriptSegment.ID> = []
    /// Whether auto-scroll should follow streaming output.
    private var shouldAutoScroll: Bool { !userHasScrolledUp }
    private var animationsDisabled: Bool { reduceMotion || motionPaused }

    var body: some View {
        let _ = evaluationProbe?.record()
        let messages = state.messages
        let showWorkingTail = state.hasActiveTurn && state.status.isWorking && state.question == nil
        let segmentation = AgentTranscriptSegmentation.build(
            messages,
            peekState: peekState,
            showWorkingTail: showWorkingTail,
            kickoffPrompt: state.transcriptTruncated ? nil : kickoffPrompt
        )
        let focusedTarget = AgentTranscriptSegmentation.FocusedTranscriptTarget(
            entryID: state.focusedEntryID,
            blockIndex: state.focusedBlockIndex
        )

        ScrollViewReader { proxy in
            ZStack {
            ScrollView(.vertical) {
                // Rows meet without spacing: each segment adds the gap its turn placement asks for, so one reply's rows form one box.
                LazyVStack(spacing: 0) {
                    if state.transcriptTruncated {
                        olderMessagesOmittedIndicator
                    }

                    ForEach(Array(segmentation.segments.enumerated()), id: \.element.id) { index, segment in
                        let previousKind = index > 0 ? segmentation.segments[index - 1].kind : nil
                        let isHovered = hoveredUserID == segment.id
                            || segment.replyGroupID.map { hoveredReplyGroupIDs.contains($0) } == true
                        segmentRow(
                            segment,
                            previousKind: previousKind,
                            messages: messages,
                            activeUserID: segmentation.activeUserID,
                            focusedTarget: focusedTarget
                        )
                        .id(segment.id)
                        .zIndex(isHovered ? 1 : 0)
                    }

                    Color.clear
                        .frame(height: Spacing.xl)
                        .id(Self.bottomSentinelID)
                        .accessibilityHidden(true)
                }
                .padding(.top, Spacing.lg)
                .conversationColumn()
                .modernOverlayScrollbars()
            }
            .coordinateSpace(name: "transcriptScroll")
            .overlay {
                TranscriptPointerMotionObserver(
                    onMove: { location in
                        if scrollBookkeeping.hoverGate.pointerMoved(to: location) {
                            syncDisplayedHover()
                        }
                    },
                    onExit: {
                        if scrollBookkeeping.hoverGate.pointerExited() {
                            syncDisplayedHover()
                        }
                    }
                )
            }
            .scrollPosition($position)
            // Open at the newest message. Short child activity reads from its heading, not the composer.
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(followStreamingRevisions ? .top : .bottom, for: .alignment)
            .onChange(of: RailChoiceUpdate(
                transcriptRevision: state.transcriptRevision,
                showWorkingTail: showWorkingTail,
                peekSteps: peekState?.metadata.steps
            ), initial: true) {
                state.reconcileRailChoices(in: segmentation.segments, messages: messages)
                state.applyPendingRailToggle(in: segmentation.segments, messages: messages)
            }
            .onChange(of: state.pendingRailToggleRevision, initial: true) {
                state.applyPendingRailToggle(in: segmentation.segments, messages: messages)
            }
            .onChange(of: state.pendingScrollCommandRevision, initial: true) {
                guard let cmd = state.consumePendingScrollCommand() else { return }
                let animation: Animation? = animationsDisabled ? nil : .easeOut(duration: 0.15)
                switch cmd {
                case .pageDown:
                    scrollBookkeeping.preFocusOffsetY = nil
                    scrollBookkeeping.preFocusAnchor = nil
                    let delta = (scrollBookkeeping.transcriptViewportHeight * 0.5).rounded()
                    guard delta > 0 else { return }
                    let maxY = max(0, scrollBookkeeping.scrollContentHeight - scrollBookkeeping.transcriptViewportHeight)
                    let nextY = min(maxY, max(0, scrollBookkeeping.scrollOffsetY + delta))
                    guard abs(nextY - scrollBookkeeping.scrollOffsetY) >= 0.5 else { return }
                    cancelJumpToBottom()
                    setScrolledUp(true)
                    withAnimation(animation) {
                        position.scrollTo(y: nextY)
                    }
                    scheduleDebouncedAnchorReport()
                case .pageUp:
                    scrollBookkeeping.preFocusOffsetY = nil
                    scrollBookkeeping.preFocusAnchor = nil
                    let delta = (scrollBookkeeping.transcriptViewportHeight * 0.5).rounded()
                    guard delta > 0 else { return }
                    let nextY = max(0, scrollBookkeeping.scrollOffsetY - delta)
                    guard abs(nextY - scrollBookkeeping.scrollOffsetY) >= 0.5 else { return }
                    cancelJumpToBottom()
                    setScrolledUp(true)
                    withAnimation(animation) {
                        position.scrollTo(y: nextY)
                    }
                    scheduleDebouncedAnchorReport()
                case .bottom:
                    scrollBookkeeping.preFocusOffsetY = nil
                    scrollBookkeeping.preFocusAnchor = nil
                    scrollBookkeeping.scrollHandledFocusTarget = focusedTarget.entryID > 0 ? focusedTarget : nil
                    jumpToBottom(proxy: proxy, lastSegmentID: segmentation.segments.last?.id)
                case .top:
                    scrollBookkeeping.preFocusOffsetY = nil
                    scrollBookkeeping.preFocusAnchor = nil
                    scrollBookkeeping.scrollHandledFocusTarget = focusedTarget.entryID > 0 ? focusedTarget : nil
                    cancelJumpToBottom()
                    setScrolledUp(true)
                    withAnimation(animation) {
                        position.scrollTo(edge: .top)
                    }
                    scheduleDebouncedAnchorReport()
                }
            }
            .onChange(of: state.transcriptEpoch) { _, _ in
                cancelPendingAnchorReport()
                cancelJumpToBottom()
                cancelJumpToPrompt()
                cancelCoalescedFollow()
                if hasMeasuredActivePrompt { hasMeasuredActivePrompt = false }
                scrollBookkeeping.lastReportedAnchor = nil
                scrollBookkeeping.scrollHandledFocusTarget = nil
                scrollBookkeeping.preFocusOffsetY = nil
                scrollBookkeeping.preFocusAnchor = nil
                scrollBookkeeping.navigableItemFrames = []
                scrollBookkeeping.pendingInitialAnchorReport = false
                scrollBookkeeping.lastScrollGeometry = nil
                scrollBookkeeping.isRecoveringOvershoot = false
                if scrollBookkeeping.hoverGate.reset() {
                    syncDisplayedHover()
                }
            }
            .onChange(of: state.visible) { _, visible in
                if !visible {
                    cancelPendingAnchorReport()
                    cancelJumpToBottom()
                    cancelJumpToPrompt()
                    cancelCoalescedFollow()
                    scrollBookkeeping.lastReportedAnchor = nil
                    scrollBookkeeping.scrollHandledFocusTarget = nil
                    scrollBookkeeping.preFocusOffsetY = nil
                    scrollBookkeeping.preFocusAnchor = nil
                    scrollBookkeeping.pendingInitialAnchorReport = false
                    scrollBookkeeping.lastScrollGeometry = nil
                    scrollBookkeeping.isRecoveringOvershoot = false
                    if scrollBookkeeping.hoverGate.reset() {
                        syncDisplayedHover()
                    }
                }
            }
            .onDisappear {
                cancelPendingAnchorReport()
                cancelJumpToBottom()
                cancelJumpToPrompt()
                cancelCoalescedFollow()
            }
            .onPreferenceChange(NavigableItemFramesKey.self) { frames in
                scrollBookkeeping.navigableItemFrames = frames
                if scrollBookkeeping.pendingInitialAnchorReport, !frames.isEmpty {
                    scrollBookkeeping.pendingInitialAnchorReport = false
                    reportVisibleAnchorNow()
                }
            }
            .onChange(of: state.promptFocused) { _, promptFocused in
                if promptFocused {
                    scrollBookkeeping.preFocusOffsetY = nil
                    scrollBookkeeping.preFocusAnchor = nil
                }
            }
            .onChange(of: focusedTarget) { oldTarget, target in
                handleFocusedTargetChange(
                    from: oldTarget,
                    to: target,
                    proxy: proxy,
                    segmentation: segmentation,
                    messages: messages
                )
            }
            .onScrollPhaseChange { _, newPhase in
                let userScrolling = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
                scrollBookkeeping.isUserScrolling = userScrolling
                if userScrolling {
                    cancelCoalescedFollow()
                    if focusedTarget.entryID > 0 {
                        scrollBookkeeping.preFocusOffsetY = nil
                        scrollBookkeeping.preFocusAnchor = nil
                    }
                } else if shouldAutoScroll,
                          !scrollBookkeeping.jumpingToPrompt,
                          let lastGeometry = scrollBookkeeping.lastScrollGeometry,
                          TranscriptFollow.isBottomOvershoot(lastGeometry, isRubberBanding: false) {
                    reportOvershootIncidentIfNeeded(lastGeometry)
                    cancelCoalescedFollow()
                    scrollToBottom(proxy: proxy)
                }
            }
            .onScrollGeometryChange(for: TranscriptScrollGeometry.self) { geometry in
                TranscriptScrollGeometry(
                    offsetY: geometry.contentOffset.y.rounded(),
                    visibleHeight: geometry.visibleRect.height.rounded(),
                    contentHeight: geometry.contentSize.height.rounded(),
                    rowCount: state.messages.count
                )
            } action: { old, new in
                scrollBookkeeping.transcriptViewportHeight = new.visibleHeight
                scrollBookkeeping.scrollOffsetY = new.offsetY
                scrollBookkeeping.scrollContentHeight = new.contentHeight
                scrollBookkeeping.lastScrollGeometry = new
                let overflowing = new.contentHeight > new.visibleHeight + Spacing.xl
                if overflowing != isTranscriptOverflowing {
                    isTranscriptOverflowing = overflowing
                }
                let pastSticky = new.offsetY > Spacing.section
                if pastSticky != hasScrolledPastStickyThreshold {
                    hasScrolledPastStickyThreshold = pastSticky
                }
                let overshot = !scrollBookkeeping.jumpingToPrompt
                    && TranscriptFollow.isBottomOvershoot(new, isRubberBanding: scrollBookkeeping.isUserScrolling)
                if overshot {
                    reportOvershootIncidentIfNeeded(new)
                } else if !TranscriptFollow.isBottomOvershoot(new, isRubberBanding: false) {
                    scrollBookkeeping.isRecoveringOvershoot = false
                }
                let decision = TranscriptFollow.decide(
                    following: shouldAutoScroll,
                    turnActive: state.hasActiveTurn,
                    jumpingToBottom: scrollBookkeeping.jumpingToBottom,
                    allowUpwardHold: scrollBookkeeping.isUserScrolling,
                    holdingForNavigation: scrollBookkeeping.jumpingToPrompt,
                    isRubberBanding: scrollBookkeeping.isUserScrolling,
                    from: old,
                    to: new
                )
                let transcriptMovedAutomatically: Bool
                if case .following = decision {
                    transcriptMovedAutomatically = new.offsetY != old.offsetY
                        || new.contentHeight != old.contentHeight
                        || new.visibleHeight != old.visibleHeight
                } else {
                    transcriptMovedAutomatically = false
                }
                if transcriptMovedAutomatically,
                   scrollBookkeeping.hoverGate.suppressForAutomaticMovement() {
                    syncDisplayedHover()
                }
                // Output that outruns the view is not a scroll, so it never shows the pill or tells the BEAM that you scrolled away.
                switch decision {
                case .following(let catchUp):
                    setScrolledUp(false, preservePreFocus: focusedTarget.entryID > 0)
                    if catchUp {
                        cancelCoalescedFollow()
                        scrollToBottom(
                            proxy: proxy,
                            lastSegmentID: scrollBookkeeping.jumpingToBottom ? segmentation.segments.last?.id : nil
                        )
                    }
                case .holding:
                    cancelJumpToBottom()
                    cancelCoalescedFollow()
                    let wasScrolledUp = userHasScrolledUp
                    setScrolledUp(true)
                    if wasScrolledUp {
                        scheduleDebouncedAnchorReport()
                    }
                }
            }
            .onChange(of: segmentation.activeUserID) { _, _ in
                if activePromptScrolledPastTop { activePromptScrolledPastTop = false }
                if hasMeasuredActivePrompt { hasMeasuredActivePrompt = false }
                scrollBookkeeping.activePromptLastMaxY = nil
            }
            .onChange(of: FollowTrigger(
                transcriptRevision: state.transcriptRevision,
                messageCount: state.messages.count
            )) { old, new in
                // Coalesce revision-driven follow scrolls until after SwiftUI finishes measuring updated rows so LazyVStack estimates cannot overshoot past the bottom.
                guard shouldAutoScroll, !scrollBookkeeping.jumpingToPrompt, !scrollBookkeeping.isUserScrolling else { return }
                let rowAdded = new.messageCount != old.messageCount
                if rowAdded || state.hasActiveTurn || followStreamingRevisions {
                    scheduleCoalescedScrollToBottom(
                        proxy: proxy,
                        lastSegmentID: rowAdded ? segmentation.segments.last?.id : nil
                    )
                }
            }

            if let activeUserID = segmentation.activeUserID,
               let activeUserText = segmentation.activeUserText,
               isTranscriptOverflowing,
               activePromptScrolledPastTop || (!hasMeasuredActivePrompt && !userHasScrolledUp && hasScrolledPastStickyThreshold) {
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        stickyPromptBar(id: activeUserID, text: activeUserText)
                            .padding(.vertical, Spacing.sm)
                            .conversationColumn()
                        Rectangle()
                            .fill(theme.roleColor(.border).opacity(0.45))
                            .frame(height: Spacing.pixel)
                    }
                    .background(theme.editorBg)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(animationsDisabled ? nil : .easeOut(duration: 0.14), value: activePromptScrolledPastTop)
            }

            // Keep the latest-output action available only when the transcript overflows.
            if userHasScrolledUp && isTranscriptOverflowing {
                VStack {
                    Spacer()
                    Button {
                        jumpToBottom(proxy: proxy, lastSegmentID: segmentation.segments.last?.id)
                    } label: {
                        followOutputPillLabel
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Follow output")
                    .accessibilityHint("Scrolls to latest content and resumes auto-scroll")
                    .padding(.bottom, Spacing.md)
                }
                .transition(.opacity)
                .animation(
                    animationsDisabled ? nil : .easeOut(duration: 0.2),
                    value: userHasScrolledUp
                )
            }
            }
        }
    }

    // MARK: - Messages
    private var olderMessagesOmittedIndicator: some View {
        Button {
            sendAction?(.executeCommand(name: "agent_retained_history"))
        } label: {
            Text("Browse earlier messages")
                .font(Typography.font(.small, weight: .medium))
                .foregroundStyle(theme.agentMutedFg)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.xs)
                .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentCodeBg.opacity(0.75)))
                .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(theme.agentCodeBorder.opacity(0.25), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(sendAction == nil)
        .frame(maxWidth: .infinity, alignment: .center)
        .accessibilityHint("Earlier session messages are outside the current display.")
    }


    @ViewBuilder
    private func segmentRow(
        _ segment: AgentTranscriptSegment,
        previousKind: AgentTranscriptSegment.Kind? = nil,
        messages: AgentTranscriptMessages,
        activeUserID: Int?,
        focusedTarget: AgentTranscriptSegmentation.FocusedTranscriptTarget
    ) -> some View {
        let placement = segment.placement
        if placement.speaker == .system {
            systemSegmentView(segment, messages: messages, focusedTarget: focusedTarget)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, placement.gap.height)
        } else if placement.speaker == .you {
            let shape = RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius)
            let hoverMetaText = AgentConversationTime.hoverMetadataParts(
                occurredAtUnixMs: segment.occurredAtUnixMs,
                usage: nil,
                turnNumber: segment.turnNumber
            ).joined(separator: " · ")
            let isUserFocused: Bool = {
                guard case .message(let offset) = segment.kind else { return false }
                return focusedTarget.entryID > 0
                    && focusedTarget.blockIndex == -1
                    && Int(focusedTarget.entryID) == messages[offset].id
            }()
            let baseRow = VStack(alignment: .leading, spacing: ConversationMetrics.turnSpeakerGap) {
                switch segment.kind {
                case .message(let offset):
                    messageView(messages[offset], index: offset, focusedTarget: focusedTarget, segment: segment)
                default:
                    EmptyView()
                }
                if isUserFocused {
                    let userEntryID: Int = {
                        if case .message(let offset) = segment.kind {
                            return messages[offset].id
                        }
                        return 0
                    }()
                    let epoch = state.transcriptEpoch
                    AgentFocusedMetaStrip(
                        occurredAtUnixMs: segment.occurredAtUnixMs,
                        usage: nil,
                        turnNumber: segment.turnNumber,
                        actions: [
                            AgentMetaAction(
                                id: "copy-message",
                                label: "Y copy",
                                accessibleName: "Copy message",
                                isEnabled: userEntryID > 0 && sendAction != nil
                            ) {
                                sendAction?(.executeCommand(name: "agent_copy_message:\(epoch):\(userEntryID)"))
                            },
                            AgentMetaAction(
                                id: "compose",
                                label: "i compose",
                                accessibleName: "Compose",
                                isEnabled: sendAction != nil
                            ) {
                                sendAction?(.executeCommand(name: "agent_focus_input"))
                            },
                        ]
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, ConversationMetrics.turnPaddingH)
            .padding(.top, ConversationMetrics.turnPaddingTop)
            .padding(.bottom, ConversationMetrics.turnPaddingBottom)
            .background {
                let fillOpacity = theme.isLightSurface ? ConversationMetrics.userCardFillOpacityLight : ConversationMetrics.userCardFillOpacity
                let borderOpacity = theme.isLightSurface ? ConversationMetrics.userCardBorderOpacityLight : ConversationMetrics.userCardBorderOpacity
                shape.fill(theme.roleColor(.surfaceRaised).opacity(fillOpacity))
                    .overlay {
                        if isUserFocused {
                            shape.fill(theme.roleColor(.focus).opacity(ConversationMetrics.focusWashOpacity))
                        }
                    }
                    .overlay(
                        shape.strokeBorder(
                            isUserFocused
                                ? theme.roleColor(.focus).opacity(ConversationMetrics.focusBorderOpacity)
                                : theme.roleColor(.border).opacity(borderOpacity),
                            lineWidth: Spacing.pixel
                        )
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .bottomTrailing) {
                if !isUserFocused, hoveredUserID == segment.id,
                   segment.turnNumber > 0 || segment.occurredAtUnixMs > 0 {
                    AgentHoverMetaPill(
                        occurredAtUnixMs: segment.occurredAtUnixMs,
                        usage: nil,
                        turnNumber: segment.turnNumber
                    )
                        .padding(.trailing, Spacing.md)
                        .alignmentGuide(.bottom) { d in d[VerticalAlignment.center] }
                }
            }
            .background {
                if case .message(let offset) = segment.kind,
                   let id = UInt32(exactly: messages[offset].id), id > 0 {
                    navigableFrameReporter(entryID: id, blockIndex: -1)
                }
            }
            .onHover { hovering in
                if scrollBookkeeping.hoverGate.setUserHovered(segment.id, hovering: hovering) {
                    syncDisplayedHover()
                }
            }
            .onDisappear {
                if scrollBookkeeping.hoverGate.setUserHovered(segment.id, hovering: false) {
                    syncDisplayedHover()
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("You")
            .accessibilityValueIfPresent(hoverMetaText)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, placement.gap.height)

            if case .message(let offset) = segment.kind,
               let activeUserID,
               messages[offset].id == activeUserID {
                baseRow
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.frame(in: .named("transcriptScroll")).maxY
                    } action: { _, maxY in
                        scrollBookkeeping.activePromptLastMaxY = maxY
                        if !hasMeasuredActivePrompt {
                            hasMeasuredActivePrompt = true
                        }
                        let scrolledPast = maxY < Spacing.lg
                        if scrolledPast != activePromptScrolledPastTop {
                            activePromptScrolledPastTop = scrolledPast
                        }
                    }
                    .onDisappear {
                        if let lastMaxY = scrollBookkeeping.activePromptLastMaxY {
                            let midpoint = max(scrollBookkeeping.transcriptViewportHeight / 2, Spacing.section)
                            let scrolledPast = lastMaxY < midpoint
                            if scrolledPast != activePromptScrolledPastTop {
                                activePromptScrolledPastTop = scrolledPast
                            }
                        }
                    }
            } else {
                baseRow
            }
        } else {
            let hoverMetaText = placement.closes
                ? AgentConversationTime.hoverMetadataParts(
                    occurredAtUnixMs: segment.occurredAtUnixMs,
                    usage: segment.usage
                ).joined(separator: " · ")
                : ""
            let isReplyFocused: Bool = {
                guard case .message(let offset) = segment.kind else { return false }
                return focusedTarget.entryID > 0
                    && focusedTarget.blockIndex == -1
                    && Int(focusedTarget.entryID) == messages[offset].id
            }()
            let replyHasCode: Bool = {
                guard isReplyFocused, case .message(let offset) = segment.kind else { return false }
                return Self.messageHasCodeBlocks(messages[offset])
            }()
            let isRailSegment: Bool = {
                if case .rail = segment.kind { return true }
                if case .workingPlaceholder = segment.kind { return true }
                return false
            }()
            let previousWasRail: Bool = {
                if case .rail = previousKind { return true }
                if case .workingPlaceholder = previousKind { return true }
                return false
            }()
            let nonOpeningTopGap: CGFloat = (isRailSegment || previousWasRail) ? Spacing.lg : Spacing.md
            let replyShape = RoundedRectangle(cornerRadius: Radius.md)
            VStack(alignment: .leading, spacing: ConversationMetrics.turnSpeakerGap) {
                switch segment.kind {
                case .message(let offset):
                    messageView(messages[offset], index: offset, focusedTarget: focusedTarget, segment: segment)
                case .rail(let range, let isActivePhase, let followedByProse):
                    let railEntries = range.map { messages[$0] }
                    let isRailFocused = focusedTarget.entryID > 0
                        && focusedTarget.blockIndex == -1
                        && railEntries.first.map { Int(focusedTarget.entryID) == $0.id } == true
                    AgentActivityRailView(
                        entries: railEntries,
                        state: state,
                        isActivePhase: isActivePhase,
                        followedByProse: followedByProse,
                        canStop: state.stopTarget?.keyHint != nil,
                        isFocused: isRailFocused,
                        sendAction: toolCallAction
                    )
                case .milestoneGroup(_, _, let labels):
                    milestoneDivider(labels: labels)
                case .timeDivider:
                    EmptyView()
                case .workingPlaceholder:
                    AgentActivityRailView(
                        entries: [],
                        state: state,
                        isActivePhase: true,
                        followedByProse: false,
                        sendAction: nil
                    )
                }
                if isReplyFocused {
                    let replyEntryID: Int = {
                        if case .message(let offset) = segment.kind {
                            return messages[offset].id
                        }
                        return 0
                    }()
                    let epoch = state.transcriptEpoch
                    let actions: [AgentMetaAction] = {
                        var list = [
                            AgentMetaAction(
                                id: "copy-reply",
                                label: "Y copy",
                                accessibleName: "Copy reply",
                                isEnabled: replyEntryID > 0 && sendAction != nil
                            ) {
                                sendAction?(.executeCommand(name: "agent_copy_message:\(epoch):\(replyEntryID)"))
                            },
                        ]
                        if replyHasCode {
                            list.append(
                                AgentMetaAction(
                                    id: "copy-code",
                                    label: "y copy code",
                                    accessibleName: "Copy code block",
                                    isEnabled: replyEntryID > 0 && sendAction != nil
                                ) {
                                    sendAction?(.executeCommand(name: "agent_copy_code_block:\(epoch):\(replyEntryID):0"))
                                }
                            )
                        }
                        list.append(
                            AgentMetaAction(
                                id: "compose",
                                label: "i compose",
                                accessibleName: "Compose",
                                isEnabled: sendAction != nil
                            ) {
                                sendAction?(.executeCommand(name: "agent_focus_input"))
                            }
                        )
                        return list
                    }()
                    AgentFocusedMetaStrip(
                        occurredAtUnixMs: segment.occurredAtUnixMs,
                        usage: segment.usage,
                        actions: actions
                    )
                }
                if let footer = segment.footer {
                    AgentReplyFooterView(footer: footer, state: state, sendAction: sendAction)
                        .padding(.top, Spacing.lg)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, isReplyFocused ? Spacing.lg : 0)
            .padding(.vertical, isReplyFocused ? Spacing.md : 0)
            .background {
                if isReplyFocused {
                    replyShape
                        .fill(theme.roleColor(.focus).opacity(ConversationMetrics.focusWashOpacity))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                if let target = segmentNavigableTarget(segment, messages: messages) {
                    navigableFrameReporter(entryID: target.entryID, blockIndex: -1)
                }
            }
            .overlay(alignment: .leading) {
                if isReplyFocused {
                    Rectangle()
                        .fill(theme.roleColor(.focus))
                        .frame(width: ConversationMetrics.focusBarWidth)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .clipShape(isReplyFocused ? AnyShape(replyShape) : AnyShape(Rectangle()))
            .overlay(alignment: .bottomTrailing) {
                if !isReplyFocused,
                   placement.closes,
                   let groupID = segment.replyGroupID,
                   hoveredReplyGroupIDs.contains(groupID),
                   segment.occurredAtUnixMs > 0 || segment.usage != nil {
                    AgentHoverMetaPill(
                        occurredAtUnixMs: segment.occurredAtUnixMs,
                        usage: segment.usage
                    )
                    .alignmentGuide(.bottom) { d in d[.top] - Spacing.hairline }
                }
            }
            .padding(.top, placement.opens ? placement.gap.height : nonOpeningTopGap)
            .padding(.bottom, placement.closes ? Spacing.xs : 0)
            .onHover { hovering in
                guard let groupID = segment.replyGroupID else { return }
                if scrollBookkeeping.hoverGate.setReplySegmentHovered(segment.id, groupID: groupID, hovering: hovering) {
                    syncDisplayedHover()
                }
            }
            .onDisappear {
                guard let groupID = segment.replyGroupID else { return }
                if scrollBookkeeping.hoverGate.setReplySegmentHovered(segment.id, groupID: groupID, hovering: false) {
                    syncDisplayedHover()
                }
            }
            .mingaTurnAccessibility(closes: placement.closes, value: hoverMetaText)
        }
    }

    @ViewBuilder
    private func systemSegmentView(
        _ segment: AgentTranscriptSegment,
        messages: AgentTranscriptMessages,
        focusedTarget: AgentTranscriptSegmentation.FocusedTranscriptTarget
    ) -> some View {
        switch segment.kind {
        case .milestoneGroup(_, let memberIDs, let labels):
            let isFocused = AgentTranscriptSegmentation.isMilestoneGroupFocused(
                memberIDs: memberIDs,
                target: focusedTarget
            )
            let shape = RoundedRectangle(cornerRadius: Radius.md)
            milestoneDivider(labels: labels)
                .padding(.horizontal, isFocused ? Spacing.lg : 0)
                .background {
                    if isFocused {
                        shape.fill(theme.roleColor(.focus).opacity(ConversationMetrics.focusWashOpacity))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .leading) {
                    if isFocused {
                        Rectangle()
                            .fill(theme.roleColor(.focus))
                            .frame(width: ConversationMetrics.focusBarWidth)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .clipShape(isFocused ? AnyShape(shape) : AnyShape(Rectangle()))
        case .timeDivider(let occurredAtUnixMs):
            AgentTimeDividerView(occurredAtUnixMs: occurredAtUnixMs)
        case .message(let offset):
            if case .system(let id, let text, let isError) = messages[offset] {
                let isFocused = focusedTarget.entryID > 0
                    && focusedTarget.blockIndex == -1
                    && Int(focusedTarget.entryID) == id
                systemMessage(messageID: id, text: text, isError: isError, isFocused: isFocused)
            }
        default:
            EmptyView()
        }
    }

    private func milestoneDivider(labels: [String]) -> some View {
        HStack(spacing: Spacing.md) {
            milestoneRule
            Text(labels.joined(separator: " · "))
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .textSelection(.enabled)
            milestoneRule
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.md + Spacing.hairline)
    }

    private var milestoneRule: some View {
        Rectangle()
            .fill(theme.agentTextFg.opacity(ConversationMetrics.dividerRuleOpacity))
            .frame(height: Spacing.pixel)
            .frame(minWidth: Spacing.lg, maxWidth: .infinity)
    }

    private func stickyPromptBar(id: Int, text: String) -> some View {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? text
        let shape = RoundedRectangle(cornerRadius: Radius.lg)

        return Button {
            startJumpToPrompt()
            let anim: Animation? = animationsDisabled ? nil : .easeOut(duration: 0.2)
            withAnimation(anim) {
                position.scrollTo(id: AgentTranscriptSegment.ID.message(id), anchor: .top)
            }
            scheduleDebouncedAnchorReport()
        } label: {
            HStack(spacing: Spacing.md) {
                AgentInlineCode.text(firstLine, step: .body, color: theme.agentSecondaryFg, theme: theme)
                    .textRenderer(InlineCodePillTextRenderer(fillColor: theme.agentCodeBg, borderColor: theme.agentTextFg.opacity(0.08)))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text("Jump to prompt ↑")
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(theme.agentMutedFg)
                    .fixedSize()
            }
            .padding(.horizontal, ConversationMetrics.stickyBarPaddingH)
            .padding(.vertical, ConversationMetrics.stickyBarPaddingV)
            .background(theme.roleColor(.surfaceRaised).opacity(0.95), in: shape)
            .overlay(shape.strokeBorder(theme.roleColor(.border).opacity(ConversationMetrics.userCardBorderOpacity), lineWidth: Spacing.pixel))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .accessibilityLabel("Jump to prompt: \(firstLine)")
    }

    /// The accent bar width kept for quiet `sent now` notices.
    static let turnEdgeWidth: CGFloat = Spacing.pixel * 3
    static let youFill = 0.08
    static let mingaFill = 0.035

    @ViewBuilder
    private func messageView(
        _ msg: ChatMessageEntry,
        index: Int,
        focusedTarget: AgentTranscriptSegmentation.FocusedTranscriptTarget,
        segment: AgentTranscriptSegment
    ) -> some View {
        if let peekState, let step = peekState.stepsByEntryID[msg.id] {
            subagentStep(step, state: peekState, window: peekState.metadata.parentWindowID, message: msg)
        } else {
            standardMessageView(msg, index: index, focusedTarget: focusedTarget, segment: segment)
        }
    }

    private func subagentStep(_ step: Wire.SubagentPeek.Step, state: SubagentPeekState, window: UInt16, message: ChatMessageEntry) -> some View {
        let role = switch message {
        case .toolCall(_, "task", let summary, _, _, _, _, _, _, _, _, _, _, _),
             .styledToolCall(_, "task", let summary, _, _, _, _, _, _, _, _, _, _, _):
            summary
        default: ""
        }
        return SubagentActivityRow(
            role: role, summary: step.label, report: step.report, selected: state.selectedStep == step.token,
            activate: step.token.isEmpty ? nil : sendAction.map { send in
                { send(.subagentPeek(.started, windowID: window, displayed: "", target: step.token, row: 0, column: 0)) }
            }
        )
        .onScrollVisibilityChange(threshold: 0.75) { state.setVisible(step.entryID, $0) }
        .onDisappear { state.setVisible(step.entryID, false) }
    }

    @ViewBuilder
    private func standardMessageView(
        _ msg: ChatMessageEntry,
        index: Int,
        focusedTarget: AgentTranscriptSegmentation.FocusedTranscriptTarget,
        segment: AgentTranscriptSegment
    ) -> some View {
        switch msg {
        case .user(let id, let text):
            userMessage(id: id, text: text)
        case .sentNow(let id, let text):
            sentNowMessage(id: id, text: text)
        case .assistant(_, let text):
            assistantMessage { assistantBlock(text) }
        case .styledAssistant(_, let lines):
            assistantMessage { styledAssistantBlock(lines) }
        case .assistantMarkdown(let id, let blocks):
            let focusedBlockIdx = (focusedTarget.entryID > 0 && Int(focusedTarget.entryID) == id && focusedTarget.blockIndex >= 0)
                ? Int(focusedTarget.blockIndex)
                : nil
            assistantMessage {
                assistantMarkdownBlock(
                    entryID: id,
                    blocks: blocks,
                    focusedCodeBlockIndex: focusedBlockIdx,
                    parentOccurredAtUnixMs: segment.occurredAtUnixMs,
                    parentUsage: segment.usage
                )
            }
        case .thinking(let id, let text, let collapsed, let durationMs):
            // Thinking is live while it is the newest untimed row of a running turn and has not folded yet.
            thinkingBlock(
                id: id,
                text: text,
                collapsed: collapsed,
                durationMs: durationMs,
                live: !collapsed && durationMs == 0 && state.hasActiveTurn && index == state.messages.count - 1
            )
        case .toolCall(let id, let name, let summary, let status, let isError, let collapsed, let autoApprovedScope, let durationMs, let result, _, let previewLines, let offer, let sourceOffer, let step):
            AgentToolCallCard(messageID: id, name: name, summary: summary, status: status, isError: isError, step: step, collapsed: collapsed, autoApprovedScope: autoApprovedScope, result: result, resultLines: nil, previewLines: previewLines, retainedOutputOffer: offer, sourceOffer: sourceOffer, durationMs: durationMs, canStop: state.stopTarget?.keyHint != nil, sendAction: toolCallAction)
        case .styledToolCall(let id, let name, let summary, let status, let isError, let collapsed, let autoApprovedScope, let durationMs, let resultLines, _, let previewLines, let offer, let sourceOffer, let step):
            AgentToolCallCard(messageID: id, name: name, summary: summary, status: status, isError: isError, step: step, collapsed: collapsed, autoApprovedScope: autoApprovedScope, result: nil, resultLines: resultLines, previewLines: previewLines, retainedOutputOffer: offer, sourceOffer: sourceOffer, durationMs: durationMs, canStop: state.stopTarget?.keyHint != nil, sendAction: toolCallAction)
        case .approvalToolCall(_, let name, let summary, let toolCallId, let sessionId, let requestId, let previewKind, let previewLines, let offer):
            AgentApprovalCard(name: name, summary: summary, toolCallId: toolCallId, sessionId: sessionId, requestId: requestId, previewKind: previewKind, previewLines: previewLines, offer: offer, sendAction: childAction { .toolApproval($0) })
        case .system(let id, let text, let isError):
            let isFocused = focusedTarget.entryID > 0
                && focusedTarget.blockIndex == -1
                && Int(focusedTarget.entryID) == id
            systemMessage(messageID: id, text: text, isError: isError, isFocused: isFocused)
        case .usage:
            EmptyView()
        }
    }

    // Turn boxes (docs/design/surfaces.md, Conversation and composer): the box around a row names its speaker, so a reply's text is plain text inside it.
    private func assistantMessage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Minga")
    }

    @ViewBuilder
    private func userMessage(id: Int, text: String) -> some View {
        let images = (assetThumbnailCache?.messageImages(surface: .transcript, messageID: UInt64(max(0, id))) ?? [])
            .filter { $0.endByte > $0.startByte }
        if !images.isEmpty, let cache = assetThumbnailCache {
            InlineMessageTextView(
                text: text,
                images: images,
                font: Typography.relative(to: ConversationMetrics.proseFontSize),
                textColor: theme.agentTextFg,
                rowLead: ConversationMetrics.proseLineSpacing,
                inlineMarkdownFontSize: ConversationMetrics.proseFontSize,
                themeColors: theme,
                cache: cache,
                anatomyPartName: "conversation.imageCapsule",
                onOpen: { image in
                    _ = sendAction?(.openMessageImage(
                        surface: MessageImageSurface.transcript.rawValue,
                        messageID: UInt64(max(0, id)),
                        sha256: image.sha256
                    ))
                }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            // The enclosing card provides the VoiceOver "You" label. Overriding the label on
            // selectable Text can recurse through its AppKit view when a row is recreated.
            AgentInlineCode.text(text, fontSize: ConversationMetrics.proseFontSize, color: theme.agentTextFg, theme: theme)
                .textRenderer(InlineCodePillTextRenderer(fillColor: theme.agentCodeBg, borderColor: theme.agentTextFg.opacity(0.08)))
                .textSelection(.enabled)
                .lineSpacing(ConversationMetrics.proseLineSpacing)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // A message sent into a working turn stays inside Minga's reply, where Minga read it, under a quiet "You ↑ sent now" state label.
    private func sentNowMessage(id: Int, text: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.md)
        let images = (assetThumbnailCache?.messageImages(surface: .transcript, messageID: UInt64(max(0, id))) ?? [])
            .filter { $0.endByte > $0.startByte }
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.sm) {
                Text("You")
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.agentSecondaryFg)
                Spacer(minLength: Spacing.sm)
                HStack(spacing: Spacing.hairline) {
                    Image(systemName: "arrow.up")
                        .font(Typography.font(.small))
                    Text("sent now")
                        .font(Typography.font(.small))
                }
                .foregroundStyle(theme.roleColor(.warning))
            }
            .accessibilityHidden(true)
            if !images.isEmpty, let cache = assetThumbnailCache {
                InlineMessageTextView(
                    text: text,
                    images: images,
                    font: Typography.relative(to: ConversationMetrics.proseFontSize),
                    textColor: theme.agentTextFg,
                    rowLead: ConversationMetrics.proseLineSpacing,
                    inlineMarkdownFontSize: ConversationMetrics.proseFontSize,
                    themeColors: theme,
                    cache: cache,
                    anatomyPartName: "conversation.imageCapsule",
                    onOpen: { image in
                        _ = sendAction?(.openMessageImage(
                            surface: MessageImageSurface.transcript.rawValue,
                            messageID: UInt64(max(0, id)),
                            sha256: image.sha256
                        ))
                    }
                )
            } else {
                AgentInlineCode.text(text, fontSize: ConversationMetrics.proseFontSize, color: theme.agentTextFg, theme: theme)
                    .textRenderer(InlineCodePillTextRenderer(fillColor: theme.agentCodeBg, borderColor: theme.agentTextFg.opacity(0.08)))
                    .textSelection(.enabled)
                    .lineSpacing(ConversationMetrics.proseLineSpacing)
            }
        }
        .padding(.vertical, Spacing.sm)
        .padding(.horizontal, Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            let fillOpacity = theme.isLightSurface ? ConversationMetrics.userCardFillOpacityLight : ConversationMetrics.userCardFillOpacity
            let borderOpacity = theme.isLightSurface ? ConversationMetrics.userCardBorderOpacityLight : ConversationMetrics.userCardBorderOpacity
            shape.fill(theme.roleColor(.surfaceRaised).opacity(fillOpacity))
                .overlay(shape.strokeBorder(theme.roleColor(.border).opacity(borderOpacity), lineWidth: Spacing.pixel))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("You, sent now: \(text)")
    }

    @ViewBuilder
    private func assistantBlock(_ text: String) -> some View {
        Text(text)
            .font(Typography.relative(to: ConversationMetrics.proseFontSize))
            .foregroundStyle(theme.agentTextFg.opacity(ConversationMetrics.proseOpacity))
            .textSelection(.enabled)
            .lineSpacing(ConversationMetrics.proseLineSpacing)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func styledAssistantBlock(_ lines: [[Wire.StyledTextRun]]) -> some View {
        AgentStyledBlock(lines: lines, baseFontSize: ConversationMetrics.proseFontSize, monospaced: false, softenProse: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    enum MarkdownLayoutItem: Identifiable {
        case block(Wire.AgentMarkdownBlock, topSpacing: CGFloat)
        case extraSpace(id: String, height: CGFloat)

        var id: String {
            switch self {
            case .block(let block, _): "block-\(block.id)"
            case .extraSpace(let id, _): id
            }
        }
    }

    static func markdownBlockTopSpacing(
        previous: Wire.AgentMarkdownBlockKind?,
        current: Wire.AgentMarkdownBlockKind
    ) -> CGFloat {
        guard let previous else { return 0 }
        switch (previous, current) {
        case (.listItem, .listItem):
            return ConversationMetrics.listItemGap
        case (_, .heading):
            return ConversationMetrics.headingBeforeGap
        case (.heading, _):
            return ConversationMetrics.headingAfterGap
        case (_, .listItem):
            return ConversationMetrics.listBeforeGap
        case (.listItem, _):
            return ConversationMetrics.listAfterGap
        case (_, .codeBlock), (_, .blockquote), (_, .rule), (_, .table):
            return Spacing.lg
        default:
            return ConversationMetrics.paragraphGap
        }
    }

    static func layoutMarkdownBlocks(_ blocks: [Wire.AgentMarkdownBlock]) -> [MarkdownLayoutItem] {
        var items: [MarkdownLayoutItem] = []
        items.reserveCapacity(blocks.count)
        var previous: Wire.AgentMarkdownBlockKind?
        for (index, block) in blocks.enumerated() {
            if block.kind == .spacer {
                let height = Int(block.height)
                if height > 1 {
                    items.append(.extraSpace(id: "spacer-\(block.id)-\(index)", height: CGFloat(height - 1) * Spacing.sm))
                }
                continue
            }
            let topSpacing = markdownBlockTopSpacing(previous: previous, current: block.kind)
            items.append(.block(block, topSpacing: topSpacing))
            previous = block.kind
        }
        return items
    }

    static func headingFontSize(for level: UInt8) -> CGFloat {
        switch level {
        case 0, 1: Typography.Step.heading.rawValue
        case 2: Typography.Step.toolbar.rawValue
        default: Typography.Step.title.rawValue
        }
    }

    @ViewBuilder
    private func assistantMarkdownBlock(
        entryID: Int,
        blocks: [Wire.AgentMarkdownBlock],
        focusedCodeBlockIndex: Int?,
        parentOccurredAtUnixMs: UInt64,
        parentUsage: AgentTurnUsage?
    ) -> some View {
        let items = Self.layoutMarkdownBlocks(blocks)
        let codeBlockIndices: [Int: Int] = {
            var map: [Int: Int] = [:]
            var codeIdx = 0
            for (offset, item) in items.enumerated() {
                if case .block(let block, _) = item, block.kind == .codeBlock {
                    map[offset] = codeIdx
                    codeIdx += 1
                }
            }
            return map
        }()
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                switch item {
                case .block(let block, let topSpacing):
                    let codeIdx = codeBlockIndices[offset]
                    let isFocusedCode = codeIdx != nil && codeIdx == focusedCodeBlockIndex
                    markdownBlockView(
                        block,
                        entryID: entryID,
                        codeBlockIndex: codeIdx,
                        isFocusedCode: isFocusedCode,
                        parentOccurredAtUnixMs: parentOccurredAtUnixMs,
                        parentUsage: parentUsage
                    )
                    .padding(.top, topSpacing)
                case .extraSpace(_, let height):
                    Spacer().frame(height: height)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func markdownBlockView(
        _ block: Wire.AgentMarkdownBlock,
        entryID: Int,
        codeBlockIndex: Int?,
        isFocusedCode: Bool,
        parentOccurredAtUnixMs: UInt64,
        parentUsage: AgentTurnUsage?
    ) -> some View {
        switch block.kind {
        case .paragraph:
            markdownLines(block.lines, baseFontSize: ConversationMetrics.proseFontSize, monospaced: false, softenProse: true)
        case .heading:
            markdownLines(block.lines, baseFontSize: Self.headingFontSize(for: block.level), monospaced: false, softenProse: false)
        case .listItem:
            markdownListItemView(block)
        case .blockquote:
            markdownLines(block.lines, baseFontSize: ConversationMetrics.proseFontSize, monospaced: false, softenProse: true)
                .padding(.leading, Spacing.md)
                .overlay(alignment: .leading) {
                    Rectangle().fill(theme.agentToolBorder.opacity(0.35)).frame(width: ConversationMetrics.thinkingRuleWidth)
                }
        case .rule:
            Rectangle().fill(theme.agentToolBorder.opacity(0.25)).frame(height: 1)
        case .spacer:
            EmptyView()
        case .codeBlock:
            AgentCodeCardView(
                block: block,
                transcriptEpoch: state.transcriptEpoch,
                entryID: entryID,
                codeBlockIndex: codeBlockIndex,
                isFocused: isFocusedCode,
                parentOccurredAtUnixMs: parentOccurredAtUnixMs,
                parentUsage: parentUsage,
                sendAction: sendAction
            )
            .background {
                if let id = UInt32(exactly: entryID), id > 0, let codeIdx = codeBlockIndex {
                    navigableFrameReporter(entryID: id, blockIndex: Int32(codeIdx))
                }
            }
            .id(codeBlockIndex.map { "code-\(entryID)-\($0)" } ?? "code-\(entryID)-unknown")
        case .table:
            markdownTableView(block)
        }
    }

    static func tableColumnAlignment(_ alignment: Wire.AgentMarkdownTableAlignment) -> Alignment {
        switch alignment {
        case .center: .center
        case .right: .trailing
        case .none, .left: .leading
        }
    }

    private func markdownTableView(_ block: Wire.AgentMarkdownBlock) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.lg)
        let colCount = block.tableAlignments.count
        let rowCount = block.tableRows.count
        let headerIsLastRow = rowCount == 0
        return ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(0..<colCount, id: \.self) { colIdx in
                        let cell = colIdx < block.tableHeaderCells.count ? block.tableHeaderCells[colIdx] : []
                        let align = Self.tableColumnAlignment(block.tableAlignments[colIdx])
                        let isLastCol = colIdx + 1 == colCount
                        markdownTableCell(
                            cell,
                            alignment: align,
                            isHeader: true,
                            isLastColumn: isLastCol,
                            isLastRow: headerIsLastRow,
                            isAltRow: false
                        )
                    }
                }
                ForEach(0..<rowCount, id: \.self) { rowIdx in
                    let row = block.tableRows[rowIdx]
                    let isLastRow = rowIdx + 1 == rowCount
                    let isAltRow = rowIdx % 2 == 1
                    GridRow {
                        ForEach(0..<colCount, id: \.self) { colIdx in
                            let cell = colIdx < row.count ? row[colIdx] : []
                            let align = Self.tableColumnAlignment(block.tableAlignments[colIdx])
                            let isLastCol = colIdx + 1 == colCount
                            markdownTableCell(
                                cell,
                                alignment: align,
                                isHeader: false,
                                isLastColumn: isLastCol,
                                isLastRow: isLastRow,
                                isAltRow: isAltRow
                            )
                        }
                    }
                }
            }
            .modernOverlayScrollbars()
            .background(shape.fill(theme.agentCodeBg))
            .overlay(shape.strokeBorder(theme.agentTextFg.opacity(0.12), lineWidth: Spacing.pixel))
            .clipShape(shape)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Table, \(colCount) columns, \(rowCount) rows")
        .accessibilityHint("Horizontally scrolls table content.")
    }

    private func markdownTableCell(
        _ runs: [Wire.StyledTextRun],
        alignment: Alignment,
        isHeader: Bool,
        isLastColumn: Bool,
        isLastRow: Bool,
        isAltRow: Bool
    ) -> some View {
        let cellBackground: Color = if isHeader {
            theme.agentTextFg.opacity(0.05)
        } else if isAltRow {
            theme.agentTextFg.opacity(0.025)
        } else {
            .clear
        }
        let bottomBorderOpacity: Double = isHeader ? 0.16 : 0.08
        return styledLineView(
            runs,
            baseFontSize: ConversationMetrics.proseFontSize,
            monospaced: false,
            allowHorizontalScroll: false,
            softenProse: !isHeader
        )
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.sm)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        .background(cellBackground)
        .overlay(alignment: .trailing) {
            if !isLastColumn {
                Rectangle()
                    .fill(theme.agentTextFg.opacity(0.08))
                    .frame(width: Spacing.pixel)
            }
        }
        .overlay(alignment: .bottom) {
            if !isLastRow {
                Rectangle()
                    .fill(theme.agentTextFg.opacity(bottomBorderOpacity))
                    .frame(height: Spacing.pixel)
            }
        }
    }

    private func markdownListItemView(_ block: Wire.AgentMarkdownBlock) -> some View {
        let fallbackMarker = block.ordered ? "\(block.ordinal)." : "•"
        let firstLine = block.lines.first ?? []
        let (marker, strippedFirst) = Self.extractListMarker(from: firstLine, fallback: fallbackMarker)
        let bodyLines = block.lines.isEmpty ? [] : ([strippedFirst] + block.lines.dropFirst())
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(marker)
                .font(Typography.relative(to: ConversationMetrics.proseFontSize, weight: .medium))
                .foregroundStyle(theme.agentTextFg.opacity(ConversationMetrics.listMarkerOpacity))
                .frame(minWidth: ConversationMetrics.listIndentStep, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, block.ordered ? Spacing.xs : 0)
            markdownLines(bodyLines, baseFontSize: ConversationMetrics.proseFontSize, monospaced: false, softenProse: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, (Spacing.xs - Spacing.pixel) + CGFloat(block.indent) * ConversationMetrics.listIndentStep)
    }

    static func extractListMarker(from runs: [Wire.StyledTextRun], fallback: String) -> (marker: String, runs: [Wire.StyledTextRun]) {
        guard let first = runs.first else { return (fallback, runs) }
        var text = first.text
        // Strip indentation spaces added by markdown_highlight.ex for nested lists.
        while text.hasPrefix(" ") {
            text.removeFirst()
        }
        let marker: String
        if text.hasPrefix("• ") {
            marker = "•"
            text.removeFirst(2)
        } else if text.hasPrefix("- ") || text.hasPrefix("* ") {
            marker = "•"
            text.removeFirst(2)
        } else if let dotRange = text.range(of: #"^\d+\. "#, options: .regularExpression) {
            marker = String(text[dotRange]).trimmingCharacters(in: .whitespaces)
            text.removeSubrange(dotRange)
        } else {
            return (fallback, runs)
        }
        var updated = runs
        if text.isEmpty {
            updated.removeFirst()
        } else {
            updated[0] = Wire.StyledTextRun(
                text: text,
                fgR: first.fgR,
                fgG: first.fgG,
                fgB: first.fgB,
                bgR: first.bgR,
                bgG: first.bgG,
                bgB: first.bgB,
                bold: first.bold,
                italic: first.italic,
                underline: first.underline,
                code: first.code,
                linkURL: first.linkURL
            )
        }
        return (marker, updated)
    }

    @ViewBuilder
    private func markdownLines(_ lines: [[Wire.StyledTextRun]], baseFontSize: CGFloat, monospaced: Bool, softenProse: Bool = false) -> some View {
        AgentStyledBlock(lines: lines, baseFontSize: baseFontSize, monospaced: monospaced, softenProse: softenProse)
    }

    private static func messageHasCodeBlocks(_ message: ChatMessageEntry) -> Bool {
        switch message {
        case .assistantMarkdown(_, let blocks):
            return blocks.contains { $0.kind == .codeBlock }
        case .assistant(_, let text):
            return text.contains("```")
        default:
            return false
        }
    }

    private func styledLineView(_ runs: [Wire.StyledTextRun], baseFontSize: CGFloat, monospaced: Bool, allowHorizontalScroll: Bool = true, softenProse: Bool = false) -> AgentStyledLine {
        AgentStyledLine(runs: runs, baseFontSize: baseFontSize, monospaced: monospaced, allowHorizontalScroll: allowHorizontalScroll, softenProse: softenProse)
    }

    /// Live thinking shows its last few lines under "Thinking…" as they arrive. When the answer starts or the turn stops, the
    /// BEAM folds it to one row showing how long Minga thought, and a click opens or folds it again.
    @ViewBuilder
    private func thinkingBlock(id: Int, text: String, collapsed: Bool, durationMs: UInt32, live: Bool) -> some View {
        let foldedLabel = AgentChatView.foldedThoughtLabel(durationMs: durationMs)
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Button {
                if !live, let messageID = UInt32(exactly: id), messageID != 0 {
                    sendAction?(.agentToolToggle(messageID: messageID))
                }
            } label: {
                HStack(spacing: ConversationMetrics.stepMarkGap) {
                    Group {
                        if live {
                            StateMark(state: .working)
                                .frame(width: AgentToolCallCard.markSize, height: AgentToolCallCard.markSize)
                        } else {
                            Image(systemName: "brain")
                                .font(Typography.font(.emphasis))
                        }
                    }
                    .frame(width: ConversationMetrics.stepMarkColumnWidth, height: ConversationMetrics.stepMarkColumnWidth)
                    Text(live ? "Thinking…" : foldedLabel)
                        .font(Typography.font(.emphasis, weight: .medium))
                    Spacer(minLength: 0)
                    if !live {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(Typography.font(.small, weight: .medium))
                            .foregroundStyle(theme.agentMutedFg)
                    }
                }
                .frame(minHeight: ConversationMetrics.thinkingHeaderMinHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(live || sendAction == nil)
            .foregroundStyle(theme.roleColor(live ? .minga : .textMuted))
            .accessibilityLabel(live ? "Thinking" : (collapsed ? "\(foldedLabel), folded" : foldedLabel))
            .accessibilityHint(live ? "" : (collapsed ? "Opens what Minga thought" : "Folds what Minga thought"))

            if !collapsed && !text.isEmpty {
                Text(live ? Self.lastLines(of: text, count: Self.liveThinkingLines) : text)
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .textSelection(.enabled)
                    .lineSpacing(ConversationMetrics.thinkingLineSpacing)
                    .lineLimit(live ? Self.liveThinkingLines : nil)
                    .truncationMode(.head)
                    .padding(.vertical, Spacing.hairline)
                    .padding(.leading, ConversationMetrics.outerInset)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(theme.roleColor(live ? .minga : .border).opacity(live ? 0.65 : 0.85))
                            .frame(width: ConversationMetrics.thinkingRuleWidth)
                    }
                    .padding(.leading, ConversationMetrics.thinkingRuleLeadingOffset)
                    .padding(.bottom, Spacing.xs)
            }
        }
    }

    /// How many of its newest lines live thinking shows.
    static let liveThinkingLines = 3

    /// The newest `count` non-empty lines of `text`, so live thinking follows what Minga is thinking now.
    static func lastLines(of text: String, count: Int) -> String {
        text.split(whereSeparator: \.isNewline).suffix(count).joined(separator: "\n")
    }

    /// Exact copy from `MingaAgent.WorkingFolder.notice({:scratch, _})` so the notice exposes a direct Move to Project action.
    static let scratchFolderNoticeText = "Minga is working in a scratch folder. Move it to a project anytime with SPC m p."

    @ViewBuilder
    private func systemMessage(messageID: Int, text: String, isError: Bool, isFocused: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.md)
        if isError {
            let recovery = state.sendErrorRecovery.flatMap { offer in
                Int(offer.messageID) == messageID ? offer : nil
            }
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(Typography.font(.caption))
                    Text(text)
                        .font(Typography.font(.small))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let recovery {
                    sendErrorRecoveryButton(recovery)
                }
            }
            .foregroundStyle(theme.roleColor(.failure))
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.roleColor(.failure).opacity(0.075), in: shape)
            .overlay(
                shape.strokeBorder(
                    isFocused
                        ? theme.roleColor(.focus).opacity(ConversationMetrics.focusBorderOpacity)
                        : theme.roleColor(.failure).opacity(0.28),
                    lineWidth: Spacing.pixel
                )
            )
        } else if text == Self.scratchFolderNoticeText {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                systemInfoRow(text)
                scratchMoveToProjectButton
            }
            .padding(.horizontal, isFocused ? Spacing.lg : Spacing.xs)
            .padding(.vertical, isFocused ? Spacing.sm : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isFocused {
                    shape.fill(theme.roleColor(.focus).opacity(ConversationMetrics.focusWashOpacity))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .leading) {
                if isFocused {
                    Rectangle()
                        .fill(theme.roleColor(.focus))
                        .frame(width: ConversationMetrics.focusBarWidth)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .clipShape(isFocused ? AnyShape(shape) : AnyShape(Rectangle()))
        } else {
            systemInfoRow(text)
                .padding(.horizontal, isFocused ? Spacing.lg : Spacing.xs)
                .padding(.vertical, isFocused ? Spacing.sm : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    if isFocused {
                        shape.fill(theme.roleColor(.focus).opacity(ConversationMetrics.focusWashOpacity))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .leading) {
                    if isFocused {
                        Rectangle()
                            .fill(theme.roleColor(.focus))
                            .frame(width: ConversationMetrics.focusBarWidth)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .clipShape(isFocused ? AnyShape(shape) : AnyShape(Rectangle()))
        }
    }

    private func sendErrorRecoveryButton(_ recovery: AgentSendErrorRecovery) -> some View {
        let actionable = sendAction != nil && !recovery.pending
        let symbolName: String = switch recovery.kind {
        case .retry: "arrow.clockwise"
        case .signIn: "person.badge.key"
        case .chooseModel: "cpu"
        case .openMessages: "text.bubble"
        }
        return Button {
            sendAction?(.sendErrorRecovery(offer: recovery.offer, messageID: recovery.messageID, kind: recovery.kind))
        } label: {
            HStack(spacing: Spacing.xs) {
                if recovery.pending {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                } else {
                    Image(systemName: symbolName)
                        .font(Typography.font(.caption, weight: .semibold))
                }
                Text(recovery.actionLabel)
                    .font(Typography.font(.small, weight: .medium))
            }
            .foregroundStyle(
                recovery.pending
                    ? theme.agentSecondaryFg
                    : (isErrorRecoveryFocused ? theme.agentTextFg : theme.roleColor(.failure))
            )
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.xs)
            .background(
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(
                        recovery.pending
                            ? theme.agentCodeBg.opacity(0.75)
                            : theme.roleColor(.failure).opacity(isErrorRecoveryFocused ? 0.22 : 0.12)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md).strokeBorder(
                    isErrorRecoveryFocused
                        ? theme.roleColor(.focus)
                        : theme.roleColor(.failure).opacity(recovery.pending ? 0.28 : 0.35),
                    lineWidth: Spacing.pixel
                )
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .disabled(!actionable)
        .accessibilityLabel(recovery.actionLabel)
        .accessibilityHint(
            recovery.pending
                ? "Retry in progress"
                : "Runs the recovery action for this error"
        )
        .anatomyPart("conversation.errorRecovery", text: recovery.actionLabel, font: .small)
        .background {
            AgentScratchNoticeKeyboardHost(
                enabled: actionable,
                kind: .agentErrorRecovery,
                focusPolicy: editorFocusPolicy,
                onActivate: {
                    sendAction?(.sendErrorRecovery(offer: recovery.offer, messageID: recovery.messageID, kind: recovery.kind))
                },
                onFocusChange: { focused in
                    if isErrorRecoveryFocused != focused {
                        isErrorRecoveryFocused = focused
                    }
                }
            )
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }

    private func systemInfoRow(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
            Image(systemName: "info.circle")
                .font(Typography.font(.caption))
            Text(text)
                .font(Typography.font(.small))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(theme.roleColor(.textMuted))
    }

    private var scratchMoveToProjectButton: some View {
        Button {
            sendAction?(.executeCommand(name: "agent_move_to_project"))
        } label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "folder.badge.plus")
                    .font(Typography.font(.caption))
                Text("Move to Project…")
                    .font(Typography.font(.small, weight: .medium))
            }
            .foregroundStyle(isScratchMoveFocused ? theme.agentTextFg : theme.agentSecondaryFg)
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.xs)
            .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentCodeBg.opacity(0.75)))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.md).strokeBorder(
                    isScratchMoveFocused ? theme.roleColor(.focus) : theme.agentCodeBorder.opacity(0.25),
                    lineWidth: Spacing.pixel
                )
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .disabled(sendAction == nil)
        .help("Move chat to project (SPC m p)")
        .accessibilityLabel("Move to Project")
        .accessibilityHint("Moves this chat into a new or existing project (SPC m p)")
        .background {
            AgentScratchNoticeKeyboardHost(
                enabled: sendAction != nil,
                focusPolicy: editorFocusPolicy,
                onActivate: {
                    sendAction?(.executeCommand(name: "agent_move_to_project"))
                },
                onFocusChange: { focused in
                    if isScratchMoveFocused != focused {
                        isScratchMoveFocused = focused
                    }
                }
            )
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }

    // MARK: - Follow output pill

    @ViewBuilder
    private var followOutputPillLabel: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "arrow.down")
                .font(Typography.font(.caption, weight: .semibold))
            Text("Follow output")
                .font(Typography.font(.small, weight: .medium))
        }
        .foregroundStyle(theme.agentTextFg.opacity(0.8))
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: Radius.md)
                .fill(theme.agentCodeBg.opacity(0.9))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .strokeBorder(theme.agentCodeBorder.opacity(0.3), lineWidth: 1)
        )
    }

    /// Updates the local scrolled-up flag and, only on a transition, reports the
    /// pin intent to the BEAM so it owns the authoritative pin state (#2654).
    /// The frontend keeps presenting its local scroll same-frame; the report just
    /// pauses or resumes BEAM-side auto-follow of streaming output.
    private func setScrolledUp(_ scrolledUp: Bool, preservePreFocus: Bool = false) {
        guard scrolledUp != userHasScrolledUp else { return }
        userHasScrolledUp = scrolledUp
        if scrolledUp {
            cancelCoalescedFollow()
            sendAction?(.chatScrolledAwayFromBottom)
            if scrollBookkeeping.navigableItemFrames.isEmpty {
                scrollBookkeeping.pendingInitialAnchorReport = true
            } else {
                reportVisibleAnchorNow()
            }
        } else {
            if !preservePreFocus {
                scrollBookkeeping.preFocusOffsetY = nil
                scrollBookkeeping.preFocusAnchor = nil
            }
            cancelPendingAnchorReport()
            scrollBookkeeping.lastReportedAnchor = nil
            scrollBookkeeping.navigableItemFrames = []
            scrollBookkeeping.pendingInitialAnchorReport = false
            sendAction?(.chatReturnedToBottom)
        }
    }

    private func handleFocusedTargetChange(
        from oldTarget: AgentTranscriptSegmentation.FocusedTranscriptTarget,
        to target: AgentTranscriptSegmentation.FocusedTranscriptTarget,
        proxy: ScrollViewProxy,
        segmentation: AgentTranscriptSegmentation.Result,
        messages: AgentTranscriptMessages
    ) {
        let hasSavedPreFocus = scrollBookkeeping.preFocusOffsetY != nil
            || scrollBookkeeping.preFocusAnchor != nil
        if AgentTranscriptSegmentation.shouldRestorePreFocus(
            from: oldTarget,
            to: target,
            inputFocused: state.promptFocused,
            hasSavedPreFocus: hasSavedPreFocus
        ) {
            scrollBookkeeping.scrollHandledFocusTarget = nil
            let savedY = scrollBookkeeping.preFocusOffsetY
            let savedAnchor = scrollBookkeeping.preFocusAnchor
            scrollBookkeeping.preFocusOffsetY = nil
            scrollBookkeeping.preFocusAnchor = nil
            setScrolledUp(true)
            let animation: Animation? = animationsDisabled ? nil : .easeOut(duration: 0.15)
            if let savedY {
                withAnimation(animation) {
                    position.scrollTo(y: savedY)
                }
                scheduleDebouncedAnchorReport()
            } else if let anchor = savedAnchor {
                let segmentID = AgentTranscriptSegmentation.scrollSegmentID(
                    forEntryID: Int(anchor.entryID),
                    in: segmentation.segments
                )
                withAnimation(animation) {
                    position.scrollTo(id: segmentID, anchor: .center)
                    if anchor.blockIndex >= 0 {
                        proxy.scrollTo("code-\(anchor.entryID)-\(anchor.blockIndex)", anchor: .center)
                    }
                }
                scheduleDebouncedAnchorReport()
            }
            return
        }
        guard !AgentTranscriptSegmentation.shouldSkipFocusScroll(
            target: target,
            handledByScrollCommand: &scrollBookkeeping.scrollHandledFocusTarget
        ) else {
            if target.entryID == 0 {
                scrollBookkeeping.preFocusOffsetY = nil
                scrollBookkeeping.preFocusAnchor = nil
            }
            return
        }
        if oldTarget.entryID == 0 && !shouldAutoScroll && !state.promptFocused {
            scrollBookkeeping.preFocusOffsetY = scrollBookkeeping.scrollOffsetY
            if let reported = scrollBookkeeping.lastReportedAnchor {
                scrollBookkeeping.preFocusAnchor = (reported.entryID, reported.blockIndex)
            } else {
                let visibleHeight = scrollBookkeeping.lastScrollGeometry?.visibleHeight ?? 0
                scrollBookkeeping.preFocusAnchor = AgentTranscriptSegmentation.selectCenterNavigableItem(
                    frames: scrollBookkeeping.navigableItemFrames,
                    viewportHeight: visibleHeight
                )
            }
        }
        let decision = AgentTranscriptSegmentation.focusScrollDecision(
            entryID: target.entryID,
            blockIndex: target.blockIndex,
            following: shouldAutoScroll,
            in: segmentation.segments,
            messages: messages
        )
        switch decision {
        case .keepFollowing:
            return
        case .resumeFollowAndScrollToBottom:
            jumpToBottom(proxy: proxy, lastSegmentID: segmentation.segments.last?.id, preservePreFocus: true)
        case .pauseFollowAndCenter:
            setScrolledUp(true)
            let segmentID = AgentTranscriptSegmentation.scrollSegmentID(
                forEntryID: Int(target.entryID),
                in: segmentation.segments
            )
            let animation: Animation? = animationsDisabled ? nil : .easeOut(duration: 0.15)
            withAnimation(animation) {
                position.scrollTo(id: segmentID, anchor: .center)
                if target.blockIndex >= 0 {
                    proxy.scrollTo("code-\(target.entryID)-\(target.blockIndex)", anchor: .center)
                }
            }
        }
    }

    private func cancelPendingAnchorReport() {
        scrollBookkeeping.anchorDebounceTask?.cancel()
        scrollBookkeeping.anchorDebounceTask = nil
    }

    private func scheduleDebouncedAnchorReport() {
        cancelPendingAnchorReport()
        let capturedEpoch = state.transcriptEpoch
        let bookkeeping = scrollBookkeeping
        bookkeeping.anchorDebounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, userHasScrolledUp, state.visible, state.transcriptEpoch == capturedEpoch else {
                return
            }
            bookkeeping.anchorDebounceTask = nil
            reportVisibleAnchorNow()
        }
    }

    private func reportVisibleAnchorNow() {
        guard userHasScrolledUp, state.visible else { return }
        guard let anchor = AgentTranscriptSegmentation.selectCenterNavigableItem(
            frames: scrollBookkeeping.navigableItemFrames,
            viewportHeight: scrollBookkeeping.transcriptViewportHeight
        ) else {
            return
        }
        let report = ReportedAnchor(
            epoch: state.transcriptEpoch,
            entryID: anchor.entryID,
            blockIndex: anchor.blockIndex
        )
        guard report != scrollBookkeeping.lastReportedAnchor else { return }
        scrollBookkeeping.lastReportedAnchor = report
        sendAction?(.chatVisibleAnchor(epoch: report.epoch, entryID: report.entryID, blockIndex: report.blockIndex))
    }

    private func segmentNavigableTarget(
        _ segment: AgentTranscriptSegment,
        messages: AgentTranscriptMessages
    ) -> (entryID: UInt32, blockIndex: Int32)? {
        switch segment.kind {
        case .rail(let range, _, _):
            guard let first = range.first, let id = UInt32(exactly: messages[first].id), id > 0 else { return nil }
            return (id, -1)
        case .message(let offset):
            let msg = messages[offset]
            guard let id = UInt32(exactly: msg.id), id > 0 else { return nil }
            switch msg {
            case .assistant, .assistantMarkdown:
                return (id, -1)
            default:
                return nil
            }
        case .milestoneGroup, .timeDivider, .workingPlaceholder:
            return nil
        }
    }

    @ViewBuilder
    private func navigableFrameReporter(entryID: UInt32, blockIndex: Int32) -> some View {
        // Anchor frames are only read while scrolled away from the bottom; skipping the GeometryReader preference cascade while following avoids per-row layout churn during tool bursts.
        if userHasScrolledUp {
            GeometryReader { proxy in
                let frame = proxy.frame(in: .named("transcriptScroll"))
                Color.clear.preference(
                    key: NavigableItemFramesKey.self,
                    value: [
                        AgentTranscriptSegmentation.NavigableItemFrame(
                            entryID: entryID,
                            blockIndex: blockIndex,
                            minY: frame.minY,
                            maxY: frame.maxY
                        ),
                    ]
                )
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var toolCallAction: ViewActionHandler<AgentToolCallCard.Action>? {
        childAction { action in
            switch action {
            case .toggle(let messageID): .agentToolToggle(messageID: messageID)
            case .readRetainedOutput(let messageID, let offer): .agentReadRetainedOutput(messageID: messageID, offer: offer)
            case .openSource(let messageID, let offer): .agentOpenTranscriptSource(messageID: messageID, offer: offer)
            case .folderRecovery(let messageID, let offer): .agentFolderRecovery(messageID: messageID, offer: offer)
            }
        }
    }

    private func childAction<ChildAction: Sendable>(_ translate: @escaping @Sendable (ChildAction) -> AgentChatView.Action) -> ViewActionHandler<ChildAction>? {
        guard let sendAction else { return nil }
        return { action in sendAction(translate(action)) }
    }

    private func syncDisplayedHover() {
        let nextUser = scrollBookkeeping.hoverGate.displayedUserID
        let nextGroups = scrollBookkeeping.hoverGate.displayedReplyGroupIDs
        if hoveredUserID != nextUser {
            hoveredUserID = nextUser
        }
        if hoveredReplyGroupIDs != nextGroups {
            hoveredReplyGroupIDs = nextGroups
        }
    }

    private func cancelJumpToBottom() {
        scrollBookkeeping.jumpSettleTask?.cancel()
        scrollBookkeeping.jumpSettleTask = nil
        scrollBookkeeping.jumpingToBottom = false
    }

    private func cancelJumpToPrompt() {
        scrollBookkeeping.promptJumpSettleTask?.cancel()
        scrollBookkeeping.promptJumpSettleTask = nil
        scrollBookkeeping.jumpingToPrompt = false
    }

    private func cancelCoalescedFollow() {
        scrollBookkeeping.pendingFollowTask?.cancel()
        scrollBookkeeping.pendingFollowTask = nil
        scrollBookkeeping.pendingFollowLastSegmentID = nil
    }

    private func scheduleCoalescedScrollToBottom(
        proxy: ScrollViewProxy,
        lastSegmentID: AgentTranscriptSegment.ID?
    ) {
        if let lastSegmentID {
            scrollBookkeeping.pendingFollowLastSegmentID = lastSegmentID
        }
        guard scrollBookkeeping.pendingFollowTask == nil else { return }
        let capturedEpoch = state.transcriptEpoch
        let bookkeeping = scrollBookkeeping
        bookkeeping.pendingFollowTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            let targetSegmentID = bookkeeping.pendingFollowLastSegmentID
            bookkeeping.pendingFollowTask = nil
            bookkeeping.pendingFollowLastSegmentID = nil
            guard shouldAutoScroll,
                  state.transcriptEpoch == capturedEpoch,
                  !bookkeeping.jumpingToPrompt,
                  !bookkeeping.isUserScrolling
            else { return }
            scrollToBottom(proxy: proxy, lastSegmentID: targetSegmentID)
        }
    }

    private func reportOvershootIncidentIfNeeded(_ geometry: TranscriptScrollGeometry) {
        guard !scrollBookkeeping.isRecoveringOvershoot else { return }
        scrollBookkeeping.isRecoveringOvershoot = true
        PortLogger.report(
            .warning,
            "Agent chat transcript overshot bottom (offsetY=\(Int(geometry.offsetY)), visible=\(Int(geometry.visibleHeight)), content=\(Int(geometry.contentHeight)), rows=\(geometry.rowCount)); snapping back",
            to: agentChatLog
        )
    }

    /// Marks Jump to prompt as deliberate navigation and holds reading position while the animated scroll crosses bottom slack.
    private func startJumpToPrompt() {
        cancelJumpToBottom()
        cancelJumpToPrompt()
        cancelCoalescedFollow()
        scrollBookkeeping.jumpingToPrompt = true
        let bookkeeping = scrollBookkeeping
        bookkeeping.promptJumpSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            bookkeeping.jumpingToPrompt = false
            bookkeeping.promptJumpSettleTask = nil
        }
        setScrolledUp(true)
    }

    /// Resumes following and forces `LazyVStack` to materialize the last segment so jumping from scrolled-up across unlaid-out rows does not stop in an estimated gap.
    private func jumpToBottom(
        proxy: ScrollViewProxy,
        lastSegmentID: AgentTranscriptSegment.ID?,
        preservePreFocus: Bool = false
    ) {
        cancelJumpToPrompt()
        cancelJumpToBottom()
        cancelCoalescedFollow()
        scrollBookkeeping.jumpingToBottom = true
        let bookkeeping = scrollBookkeeping
        bookkeeping.jumpSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            bookkeeping.jumpingToBottom = false
            bookkeeping.jumpSettleTask = nil
        }
        setScrolledUp(false, preservePreFocus: preservePreFocus)
        scrollToBottom(proxy: proxy, lastSegmentID: lastSegmentID)
    }

    /// Snaps to the bottom sentinel without starting an AppKit `NSClipView` animation, preventing overlapping scroll animations and LazyVStack height-estimate overshoot during streaming, tool bursts, and lazy-stack jumps.
    private func scrollToBottom(
        proxy: ScrollViewProxy,
        lastSegmentID: AgentTranscriptSegment.ID? = nil
    ) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let lastSegmentID {
                proxy.scrollTo(lastSegmentID, anchor: .bottom)
            }
            proxy.scrollTo(Self.bottomSentinelID, anchor: .bottom)
        }
    }
}

private struct AgentTimeDividerView: View {
    let occurredAtUnixMs: UInt64
    @Environment(\.themeColors) private var theme
    @Environment(\.motionPaused) private var motionPaused
    @Environment(\.agentConversationReferenceNow) private var referenceNow
    @State private var frozenNow = Date()

    var body: some View {
        let date = Date(timeIntervalSince1970: Double(occurredAtUnixMs) / 1_000)
        if motionPaused {
            dividerContent(label: AgentConversationTime.relativeLabel(for: date, now: referenceNow ?? frozenNow))
        } else {
            TimelineView(.periodic(from: date, by: AgentConversationTime.secondsPerMinute)) { context in
                dividerContent(label: AgentConversationTime.relativeLabel(for: date, now: referenceNow ?? context.date))
            }
        }
    }

    private func dividerContent(label: String) -> some View {
        HStack(spacing: Spacing.md) {
            rule
            Text(label)
                .font(Typography.font(.caption))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .fixedSize()
            rule
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.sm)
        .accessibilityElement(children: .combine)
    }

    private var rule: some View {
        Rectangle()
            .fill(theme.agentTextFg.opacity(ConversationMetrics.dividerRuleOpacity))
            .frame(height: Spacing.pixel)
            .frame(minWidth: Spacing.lg, maxWidth: .infinity)
    }
}

private extension View {
    @ViewBuilder
    func accessibilityValueIfPresent(_ value: String) -> some View {
        if value.isEmpty {
            self
        } else {
            self.accessibilityValue(value)
        }
    }

    @ViewBuilder
    func mingaTurnAccessibility(closes: Bool, value: String) -> some View {
        if closes, !value.isEmpty {
            self
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Minga")
                .accessibilityValue(value)
        } else {
            self
        }
    }
}

private struct AgentHoverMetaPill: View {
    let occurredAtUnixMs: UInt64
    let usage: AgentTurnUsage?
    var turnNumber: UInt32 = 0
    @Environment(\.themeColors) private var theme

    var body: some View {
        let parts = AgentConversationTime.hoverMetadataParts(
            occurredAtUnixMs: occurredAtUnixMs,
            usage: usage,
            turnNumber: turnNumber
        )
        if !parts.isEmpty {
            let label = parts.joined(separator: " · ")
            Text(label)
                .font(Typography.font(.caption))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, Spacing.hairline)
                .background(Capsule().fill(theme.editorBg.opacity(ConversationMetrics.hoverMetaPillOpacity)))
                .overlay(Capsule().strokeBorder(theme.roleColor(.border).opacity(ConversationMetrics.hoverMetaBorderOpacity), lineWidth: Spacing.pixel))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct AgentMetaAction: Identifiable {
    let id: String
    let label: String
    let accessibleName: String
    var isEnabled: Bool = true
    let action: () -> Void
}

private struct AgentCodeCardView: View {
    let block: Wire.AgentMarkdownBlock
    let transcriptEpoch: UInt32
    let entryID: Int
    let codeBlockIndex: Int?
    let isFocused: Bool
    let parentOccurredAtUnixMs: UInt64
    let parentUsage: AgentTurnUsage?
    let sendAction: ViewActionHandler<AgentChatView.Action>?

    @Environment(\.themeColors) private var theme
    @State private var copied = false
    @State private var copiedTask: Task<Void, Never>?
    @State private var applied = false
    @State private var appliedTask: Task<Void, Never>?

    private var canTargetBlock: Bool {
        entryID > 0 && codeBlockIndex != nil && sendAction != nil
    }

    private var hasTargetPath: Bool {
        !block.targetPath.isEmpty
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.lg)
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.sm) {
                Text(block.label.isEmpty ? "Code" : block.label)
                    .font(Typography.font(.caption, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.agentTextFg.opacity(0.55))
                    .fixedSize()
                if hasTargetPath {
                    Text(block.targetPath)
                        .font(Typography.font(.caption, design: .monospaced))
                        .foregroundStyle(theme.agentTextFg.opacity(0.38))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !block.isComplete {
                    Text("streaming")
                        .font(Typography.font(.caption, design: .monospaced))
                        .foregroundStyle(theme.agentTextFg.opacity(0.38))
                        .fixedSize()
                }
                Spacer(minLength: Spacing.xs)
                if hasTargetPath {
                    codeActionButton(
                        title: applied ? "Sent" : "Apply",
                        systemImage: applied ? "checkmark" : "arrow.right.doc.on.clipboard",
                        accessibleName: applied ? "Apply requested" : "Apply code block",
                        helpText: "Compare proposed code (ga)",
                        isConfirmed: applied,
                        isEnabled: canTargetBlock && block.isComplete,
                        anatomyPart: "agentCodeCard.applyButton",
                        action: triggerApply
                    )
                }
                codeActionButton(
                    title: copied ? "Copied" : "Copy",
                    systemImage: copied ? "checkmark" : "doc.on.doc",
                    accessibleName: copied ? "Copied code block" : "Copy code block",
                    helpText: "Copy code block (y)",
                    isConfirmed: copied,
                    isEnabled: canTargetBlock,
                    anatomyPart: "agentCodeCard.copyButton",
                    action: triggerCopy
                )
            }

            ScrollView(.horizontal) {
                AgentStyledBlock(
                    lines: block.lines,
                    baseFontSize: Typography.Step.body.rawValue,
                    monospaced: true,
                    allowHorizontalScroll: false
                )
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, Spacing.hairline)
                .modernOverlayScrollbars()
            }

            if isFocused {
                AgentFocusedMetaStrip(
                    occurredAtUnixMs: parentOccurredAtUnixMs,
                    usage: parentUsage,
                    actions: [
                        AgentMetaAction(
                            id: "copy-code",
                            label: "y copy code",
                            accessibleName: "Copy code block",
                            isEnabled: canTargetBlock,
                            action: triggerCopy
                        ),
                        AgentMetaAction(
                            id: "apply-code",
                            label: "ga apply",
                            accessibleName: "Apply code block",
                            isEnabled: canTargetBlock && block.isComplete,
                            action: triggerApply
                        ),
                        AgentMetaAction(
                            id: "copy-reply",
                            label: "Y copy reply",
                            accessibleName: "Copy reply",
                            isEnabled: entryID > 0 && sendAction != nil
                        ) {
                            sendAction?(.executeCommand(name: "agent_copy_message:\(transcriptEpoch):\(entryID)"))
                        },
                        AgentMetaAction(
                            id: "compose",
                            label: "i compose",
                            accessibleName: "Compose",
                            isEnabled: sendAction != nil
                        ) {
                            sendAction?(.executeCommand(name: "agent_focus_input"))
                        },
                    ]
                )
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md + Spacing.hairline)
        .background {
            shape.fill(theme.agentCodeBg)
                .overlay {
                    if isFocused {
                        shape.fill(theme.roleColor(.focus).opacity(ConversationMetrics.focusWashOpacity))
                    }
                }
        }
        .overlay(
            shape.strokeBorder(
                isFocused
                    ? theme.roleColor(.focus).opacity(ConversationMetrics.focusBorderOpacity)
                    : theme.agentTextFg.opacity(0.09),
                lineWidth: Spacing.pixel
            )
        )
        .overlay(alignment: .leading) {
            if isFocused {
                Rectangle()
                    .fill(theme.roleColor(.focus))
                    .frame(width: ConversationMetrics.focusBarWidth)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .clipShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(codeBlockAccessibilityLabel)
        .accessibilityHint("Horizontally scrolls code content.")
        .onDisappear {
            copiedTask?.cancel()
            copiedTask = nil
            appliedTask?.cancel()
            appliedTask = nil
        }
    }

    private func codeActionButton(
        title: String,
        systemImage: String,
        accessibleName: String,
        helpText: String,
        isConfirmed: Bool,
        isEnabled: Bool,
        anatomyPart: String,
        action: @escaping () -> Void
    ) -> some View {
        let fgColor = isConfirmed ? theme.roleColor(.done) : theme.agentTextFg.opacity(0.68)
        let borderColor = isConfirmed ? theme.roleColor(.done).opacity(0.35) : theme.agentTextFg.opacity(0.14)
        return Button(action: action) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: systemImage)
                    .font(Typography.font(.micro, weight: .medium))
                Text(title)
                    .font(Typography.font(.caption, weight: .medium, design: .monospaced))
            }
            .foregroundStyle(isEnabled ? fgColor : theme.agentTextFg.opacity(0.32))
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.hairline)
            .background(RoundedRectangle(cornerRadius: Radius.sm).fill(theme.agentTextFg.opacity(isConfirmed ? 0.06 : 0.03)))
            .overlay(RoundedRectangle(cornerRadius: Radius.sm).strokeBorder(borderColor, lineWidth: Spacing.pixel))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!isEnabled)
        .fixedSize()
        .help(helpText)
        .accessibilityLabel(accessibleName)
        .anatomyPart(anatomyPart, text: title)
    }

    private func triggerCopy() {
        guard let codeIdx = codeBlockIndex, entryID > 0 else { return }
        sendAction?(.executeCommand(name: "agent_copy_code_block:\(transcriptEpoch):\(entryID):\(codeIdx)"))
        copied = true
        copiedTask?.cancel()
        copiedTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    private func triggerApply() {
        guard let codeIdx = codeBlockIndex, entryID > 0 else { return }
        sendAction?(.executeCommand(name: "agent_apply_code_block:\(transcriptEpoch):\(entryID):\(codeIdx)"))
        applied = true
        appliedTask?.cancel()
        appliedTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            applied = false
        }
    }

    private var codeBlockAccessibilityLabel: String {
        let language = block.label.isEmpty ? "Code" : block.label
        let state = block.isComplete ? "complete" : "streaming"
        return "Code block, \(language), \(block.lines.count) lines, \(state)"
    }
}

private struct AgentFocusedMetaStrip: View {
    let occurredAtUnixMs: UInt64
    let usage: AgentTurnUsage?
    var turnNumber: UInt32 = 0
    let actions: [AgentMetaAction]
    @Environment(\.themeColors) private var theme

    var body: some View {
        let meta = AgentConversationTime.hoverMetadataParts(
            occurredAtUnixMs: occurredAtUnixMs,
            usage: usage,
            turnNumber: turnNumber
        )
        if !meta.isEmpty || !actions.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Rectangle()
                    .fill(theme.roleColor(.focus).opacity(0.16))
                    .frame(height: Spacing.pixel)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        actionRow
                        Spacer(minLength: Spacing.sm)
                        metadataText
                    }
                    VStack(alignment: .leading, spacing: Spacing.hairline) {
                        actionRow
                        metadataText
                    }
                }
            }
            .padding(.top, Spacing.sm)
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        if !actions.isEmpty {
            AgentMetaWrapLayout(spacing: Spacing.xs, rowGap: Spacing.hairline) {
                ForEach(Array(actions.enumerated()), id: \.element.id) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        Button(action: item.action) {
                            Text(item.label)
                                .font(Typography.font(.caption, design: .monospaced))
                                .foregroundStyle(item.isEnabled ? theme.roleColor(.focus) : theme.roleColor(.focus).opacity(0.42))
                                .lineLimit(1)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .disabled(!item.isEnabled)
                        .fixedSize()
                        .accessibilityLabel(item.accessibleName)
                        if index + 1 < actions.count {
                            Text("·")
                                .font(Typography.font(.caption, design: .monospaced))
                                .foregroundStyle(theme.roleColor(.focus).opacity(0.55))
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var metadataText: some View {
        let meta = AgentConversationTime.hoverMetadataParts(
            occurredAtUnixMs: occurredAtUnixMs,
            usage: usage,
            turnNumber: turnNumber
        )
        if !meta.isEmpty {
            Text(meta.joined(separator: " · "))
                .font(Typography.font(.caption, design: .monospaced).monospacedDigit())
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .fixedSize()
        }
    }
}

private struct AgentMetaWrapLayout: Layout {
    let spacing: CGFloat
    let rowGap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + rowGap
                rowHeight = 0
            }
            x += size.width + spacing
            usedWidth = max(usedWidth, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + rowGap
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct AgentReplyFooterView: View {
    let footer: Wire.AgentReplyFooter
    let state: AgentChatState
    let sendAction: ViewActionHandler<AgentChatView.Action>?
    @Environment(\.themeColors) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.md)
        Group {
            switch footer {
            case .waiting(let label):
                HStack(spacing: Spacing.sm) {
                    StateMark(state: .needsYou)
                        .frame(width: ConversationMetrics.stepMarkColumnWidth, height: ConversationMetrics.stepMarkColumnWidth)
                        .accessibilityHidden(true)
                    Text(label)
                        .foregroundStyle(theme.stateColor(.needsYou))
                }

            case let .changed(label, duration):
                // Capture the target with this button, not from state when the click arrives.
                changedSummary(label: label, duration: duration,
                               reviewKey: state.replyReviewKey, target: state.paneTarget)
            }
        }
        .font(Typography.font(.small))
        .foregroundStyle(theme.roleColor(.textMuted))
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
        .background(theme.roleColor(.surfaceBar).opacity(ConversationMetrics.replyFooterBgOpacity), in: shape)
        .overlay(shape.strokeBorder(theme.roleColor(.border).opacity(ConversationMetrics.replyFooterBorderOpacity), lineWidth: Spacing.pixel))
        .frame(maxWidth: .infinity, alignment: .leading)
        .anatomyPart("conversation.replyFooter")
    }

    private func changedSummary(label: String, duration: String, reviewKey: String?, target: AgentPaneTarget?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            Text(label).fixedSize()
            Text("·").accessibilityHidden(true)
            reviewButton(key: reviewKey, target: target).fixedSize()
            if !duration.isEmpty {
                Text("·").accessibilityHidden(true)
                Text(duration).fixedSize()
            }
        }
    }

    private func reviewButton(key: String?, target: AgentPaneTarget?) -> some View {
        Button {
            if let target {
                sendAction?(.reviewChanges(target))
            }
        } label: {
            HStack(spacing: Spacing.xs) {
                if let key {
                    Text(key)
                        .font(Typography.monospacedSmall)
                        .foregroundStyle(theme.roleColor(.minga))
                }
                Text("review")
            }
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(sendAction == nil || target == nil)
        .pointingHandCursor()
        .accessibilityLabel("Review changes")
        .accessibilityHint(key ?? "")
    }
}

// MARK: - Previews

private func agentChatPreviewState() -> AgentChatState {
    let state = AgentChatState()
    PreviewFixtures.populateAgentChat(state)
    return state
}

#Preview("Agent Chat", traits: .mingaChrome) {
    AgentChatView(state: agentChatPreviewState(), isInsertMode: false, sendAction: { _ in })
        .frame(width: 760, height: 600)
}

/// One transcript row: the stable message identity and its offset in the snapshot that produced it.
struct AgentTranscriptRow: Equatable {
    let id: Int
    let offset: Int
}

/// Transcript rows over exactly one immutable resident snapshot.
///
/// Constructing rows, reading `count`, and moving indexes visit no resident entries. A row element carries only the identity and offset, so SwiftUI's identity pass reads one stored integer per row instead of copying each message. Message content and the divider predecessor are read on demand from the same snapshot, so rows that SwiftUI evaluates after a newer frame was published still describe this snapshot.
struct AgentTranscriptRows: @MainActor RandomAccessCollection {
    /// Sequential rows through the resident in-order leaf walk.
    struct Iterator: IteratorProtocol {
        private var identities: AgentTranscriptMessages.IdentityIterator
        private var offset = 0

        fileprivate init(_ messages: AgentTranscriptMessages) {
            identities = messages.makeIdentityIterator()
        }

        mutating func next() -> AgentTranscriptRow? {
            guard let id = identities.next() else { return nil }
            defer { offset += 1 }
            return AgentTranscriptRow(id: id, offset: offset)
        }
    }

    private let messages: AgentTranscriptMessages

    init(_ messages: AgentTranscriptMessages) {
        self.messages = messages
    }

    var startIndex: Int { 0 }
    var endIndex: Int { messages.count }

    subscript(position: Int) -> AgentTranscriptRow {
        AgentTranscriptRow(id: messages.identity(at: position), offset: position)
    }

    func makeIterator() -> Iterator { Iterator(messages) }

    /// The message this row presents.
    func message(at row: AgentTranscriptRow) -> ChatMessageEntry {
        messages[row.offset]
    }

    /// Where this row sits in its turn, read from its neighbours in the same snapshot. Each user message is its own box,
    /// and a reply is one box made of every row from the end of a user message to the next one. A new exchange (a user
    /// message after a reply) is set further apart than a reply is from the message it answers.
    func turnPlacement(of row: AgentTranscriptRow) -> AgentTurnPlacement {
        let offset = row.offset
        let isUser = Self.isUser(messages[offset])
        let afterUser = offset > 0 && Self.isUser(messages[offset - 1])
        let beforeUser = offset + 1 < messages.count && Self.isUser(messages[offset + 1])
        let gap: AgentTurnPlacement.Gap
        if offset == 0 {
            gap = .none
        } else if isUser {
            gap = afterUser ? .withinExchange : .betweenExchanges
        } else {
            gap = afterUser ? .withinExchange : .none
        }
        if isUser {
            return AgentTurnPlacement(speaker: .you, opens: true, closes: true, gap: gap)
        }
        return AgentTurnPlacement(speaker: .minga, opens: offset == 0 || afterUser, closes: offset + 1 == messages.count || beforeUser, gap: gap)
    }

    private static func isUser(_ message: ChatMessageEntry) -> Bool {
        if case .user = message { return true }
        return false
    }
}

/// One transcript row's place in the turn boxes: whose box it is, whether it opens or closes that box, and the space above it.
struct AgentTurnPlacement: Equatable {
    enum Speaker: Equatable { case you, minga, system }
    enum Gap: Equatable {
        /// Inside a reply box, or the first row.
        case none
        /// Between a message and the reply to it, or between two messages in a row.
        case withinExchange
        /// Before a message that starts a new exchange.
        case betweenExchanges

        var height: CGFloat {
            switch self {
            case .none: 0
            case .withinExchange: Spacing.xl
            case .betweenExchanges: Spacing.section
            }
        }
    }

    let speaker: Speaker
    let opens: Bool
    let closes: Bool
    let gap: Gap
}

/// One top-level visual segment in `AgentConversationList`: a standalone message, a grouped activity rail,
/// or the immediate `Working…` rail shown right after prompt submission before the first step arrives.
struct AgentTranscriptSegment: Identifiable {
    nonisolated enum ID: Hashable, Sendable {
        case message(Int)
        case rail(Int)
        case milestoneGroup(Int)
        case timeDivider(Int)
        case workingPlaceholder
    }

    enum Kind {
        case message(offset: Int)
        case rail(range: Range<Int>, isActivePhase: Bool, followedByProse: Bool)
        case milestoneGroup(firstID: Int, memberIDs: [Int], labels: [String])
        case timeDivider(occurredAtUnixMs: UInt64)
        case workingPlaceholder
    }

    let id: ID
    let kind: Kind
    let placement: AgentTurnPlacement

    let timestamp: String?
    let occurredAtUnixMs: UInt64
    let turnNumber: UInt32
    let footer: Wire.AgentReplyFooter?
    let usage: AgentTurnUsage?
    let replyGroupID: ID?

    var isLiveActivity: Bool {
        switch kind {
        case .rail(_, let active, _): active
        case .workingPlaceholder: true
        default: false
        }
    }

    func matchesFocusedEntryID(_ entryID: Int) -> Bool {
        switch kind {
        case .milestoneGroup(_, let memberIDs, _):
            memberIDs.contains(entryID)
        default:
            id == .rail(entryID) || id == .message(entryID)
        }
    }
}

/// Groups contiguous non-prose activity (`Thought` and `Tool` steps) between narrative replies into
/// single-fold rails in one sequential pass over `AgentTranscriptMessages`.
enum AgentTranscriptSegmentation {
    struct Result {
        let segments: [AgentTranscriptSegment]
        let activeUserID: Int?
        let activeUserText: String?
    }

    enum FocusScrollDecision: Equatable {
        case keepFollowing
        case resumeFollowAndScrollToBottom
        case pauseFollowAndCenter
    }

    struct FocusedTranscriptTarget: Equatable, Sendable {
        let entryID: UInt32
        let blockIndex: Int32
    }

    /// Skips focus-driven scrolling when the target is empty or was already handled by a scroll command
    /// (such as `gg` / `G`) in the same commit, clearing the marker once consumed.
    nonisolated static func shouldSkipFocusScroll(
        target: FocusedTranscriptTarget,
        handledByScrollCommand: inout FocusedTranscriptTarget?
    ) -> Bool {
        guard target.entryID > 0 else {
            handledByScrollCommand = nil
            return true
        }
        if handledByScrollCommand == target {
            handledByScrollCommand = nil
            return true
        }
        handledByScrollCommand = nil
        return false
    }

    struct NavigableItemFrame: Equatable, Sendable {
        let entryID: UInt32
        let blockIndex: Int32
        let minY: CGFloat
        let maxY: CGFloat
    }

    /// Selects the navigable transcript item intersecting the vertical center of the viewport,
    /// preferring a fenced code block card over its enclosing assistant reply, and falling back
    /// to the nearest navigable item when the center lands on a gap or divider (`docs/GUI_PROTOCOL.md`).
    nonisolated static func selectCenterNavigableItem(
        frames: [NavigableItemFrame],
        viewportHeight: CGFloat
    ) -> (entryID: UInt32, blockIndex: Int32)? {
        guard !frames.isEmpty, viewportHeight > 0 else { return nil }
        let centerY = viewportHeight * 0.5
        let intersecting = frames.filter { $0.minY <= centerY && centerY <= $0.maxY }
        if let codeBlock = intersecting.first(where: { $0.blockIndex >= 0 }) {
            return (codeBlock.entryID, codeBlock.blockIndex)
        }
        if let whole = intersecting.first {
            return (whole.entryID, whole.blockIndex)
        }
        let nearest = frames.min { lhs, rhs in
            let ld = distanceToCenter(lhs, centerY: centerY)
            let rd = distanceToCenter(rhs, centerY: centerY)
            if ld != rd { return ld < rd }
            return lhs.blockIndex > rhs.blockIndex
        }
        return nearest.map { ($0.entryID, $0.blockIndex) }
    }

    private nonisolated static func distanceToCenter(_ frame: NavigableItemFrame, centerY: CGFloat) -> CGFloat {
        if centerY < frame.minY { return frame.minY - centerY }
        if centerY > frame.maxY { return centerY - frame.maxY }
        return 0
    }

    /// Returns the last navigable item matching `TranscriptNav.last/1`.
    @MainActor
    static func latestNavigableTarget(
        in segments: [AgentTranscriptSegment],
        messages: AgentTranscriptMessages
    ) -> (entryID: UInt32, blockIndex: Int32)? {
        for segment in segments.reversed() {
            switch segment.kind {
            case .rail(let range, _, _):
                if let first = range.first, let id = UInt32(exactly: messages[first].id), id > 0 {
                    return (id, -1)
                }
            case .message(let offset):
                let msg = messages[offset]
                guard let id = UInt32(exactly: msg.id), id > 0 else { continue }
                switch msg {
                case .user, .sentNow:
                    return (id, -1)
                case .assistant(_, let text):
                    let count = countFencedCodeBlocks(in: text)
                    return (id, count > 0 ? Int32(count - 1) : -1)
                case .assistantMarkdown(_, let blocks):
                    let count = blocks.reduce(0) { $0 + ($1.kind == .codeBlock ? 1 : 0) }
                    return (id, count > 0 ? Int32(count - 1) : -1)
                default:
                    continue
                }
            case .milestoneGroup, .timeDivider, .workingPlaceholder:
                continue
            }
        }
        return nil
    }

    /// Decides whether focusing `(entryID, blockIndex)` preserves/resumes auto-follow or pauses and centers.
    @MainActor
    static func focusScrollDecision(
        entryID: UInt32,
        blockIndex: Int32,
        following: Bool,
        in segments: [AgentTranscriptSegment],
        messages: AgentTranscriptMessages
    ) -> FocusScrollDecision {
        // A specific code card can have trailing prose or exceed the viewport height, so always scroll to the card instead of pinning to the bottom of the transcript.
        guard blockIndex < 0 else { return .pauseFollowAndCenter }
        if let latest = latestNavigableTarget(in: segments, messages: messages),
           latest.entryID == entryID && latest.blockIndex == blockIndex {
            return following ? .keepFollowing : .resumeFollowAndScrollToBottom
        }
        return .pauseFollowAndCenter
    }

    /// Returns whether clearing transcript focus (`nonzero -> 0`) should restore the pre-focus manual scroll anchor.
    nonisolated static func shouldRestorePreFocus(
        from oldTarget: FocusedTranscriptTarget,
        to newTarget: FocusedTranscriptTarget,
        inputFocused: Bool,
        hasSavedPreFocus: Bool
    ) -> Bool {
        oldTarget.entryID > 0 && newTarget.entryID == 0 && !inputFocused && hasSavedPreFocus
    }

    /// Resolves the scroll target segment ID for a focused entry ID, handling `.rail`, `.milestoneGroup` (any member ID), and `.message`.
    @MainActor
    static func scrollSegmentID(
        forEntryID entryID: Int,
        in segments: [AgentTranscriptSegment]
    ) -> AgentTranscriptSegment.ID {
        if let segment = segments.first(where: { $0.matchesFocusedEntryID(entryID) }) {
            return segment.id
        }
        return .message(entryID)
    }

    /// Returns whether a collapsed milestone group owns the currently focused transcript target.
    nonisolated static func isMilestoneGroupFocused(
        memberIDs: [Int],
        target: FocusedTranscriptTarget
    ) -> Bool {
        target.entryID > 0
            && target.blockIndex == -1
            && memberIDs.contains(Int(target.entryID))
    }

    private static func countFencedCodeBlocks(in text: String) -> Int {
        var count = 0
        var open = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("```") {
                if open {
                    open = false
                } else {
                    open = true
                    count += 1
                }
            }
        }
        return count
    }

    private struct RawSegment {
        let id: AgentTranscriptSegment.ID
        let anchorMessageID: Int
        let speaker: AgentTurnPlacement.Speaker
        let kind: AgentTranscriptSegment.Kind
        var timestamp: String? = nil
        var occurredAtUnixMs: UInt64 = 0
        var turnNumber: UInt32 = 0
        var footer: Wire.AgentReplyFooter? = nil
        var usage: AgentTurnUsage? = nil
    }

    @MainActor
    static func build(
        _ messages: AgentTranscriptMessages,
        peekState: SubagentPeekState?,
        showWorkingTail: Bool,
        kickoffPrompt: String? = nil,
        calendar: Calendar = .current
    ) -> Result {
        var raw: [RawSegment] = []
        var activeUserID: Int?
        var activeUserText: String?

        var railStartOffset: Int?
        var railFirstID: Int?
        var railTimestamp: String?
        var railOccurredAtMs: UInt64 = 0
        var railFooter: Wire.AgentReplyFooter?
        var milestoneFirstID: Int?
        var milestoneMemberIDs: [Int] = []
        var milestoneLabels: [String] = []
        var lastMessage: ChatMessageEntry?

        func flushRail(endingAt endOffset: Int, followedByProse: Bool, isActivePhase: Bool) {
            guard let start = railStartOffset, let firstID = railFirstID else { return }
            raw.append(RawSegment(
                id: .rail(firstID),
                anchorMessageID: firstID,
                speaker: .minga,
                kind: .rail(range: start..<endOffset, isActivePhase: isActivePhase, followedByProse: followedByProse),
                timestamp: railTimestamp,
                occurredAtUnixMs: railOccurredAtMs,
                footer: railFooter
            ))
            railStartOffset = nil
            railFirstID = nil
            railTimestamp = nil
            railOccurredAtMs = 0
            railFooter = nil
        }

        func flushMilestones() {
            guard let firstID = milestoneFirstID, !milestoneLabels.isEmpty else { return }
            raw.append(RawSegment(
                id: .milestoneGroup(firstID),
                anchorMessageID: firstID,
                speaker: .system,
                kind: .milestoneGroup(firstID: firstID, memberIDs: milestoneMemberIDs, labels: milestoneLabels)
            ))
            milestoneFirstID = nil
            milestoneMemberIDs = []
            milestoneLabels = []
        }

        func foldUsage(_ usage: AgentTurnUsage) {
            for index in raw.indices.reversed() {
                if raw[index].speaker == .minga {
                    raw[index].usage = raw[index].usage.map { $0.adding(usage) } ?? usage
                    return
                }
                if raw[index].speaker == .you {
                    return
                }
            }
        }

        var offset = 0
        var unmatchedKickoff = kickoffPrompt
        var rows = messages.makeIterator()
        while let (msg, presentation) = rows.nextWithPresentation() {
            if let kickoff = unmatchedKickoff, case .user(_, let text) = msg {
                unmatchedKickoff = nil
                if text == kickoff {
                    offset += 1
                    continue
                }
            }
            lastMessage = msg
            if case .user(let id, let text) = msg {
                activeUserID = id
                activeUserText = text
            }

            if case .usage(_, let input, let output, let cacheRead, let cacheWrite, let costMicros) = msg {
                flushRail(endingAt: offset, followedByProse: false, isActivePhase: false)
                foldUsage(AgentTurnUsage(
                    input: input,
                    output: output,
                    cacheRead: cacheRead,
                    cacheWrite: cacheWrite,
                    costMicros: costMicros
                ))
                offset += 1
                continue
            }

            let isRailActivity: Bool = {
                if let peekState, peekState.stepsByEntryID[msg.id] != nil {
                    return false
                }
                switch msg {
                case .thinking, .toolCall, .styledToolCall:
                    return true
                default:
                    return false
                }
            }()

            if isRailActivity {
                flushMilestones()
                if railStartOffset == nil {
                    railStartOffset = offset
                    railFirstID = msg.id
                    railTimestamp = presentation?.timestamp
                    railOccurredAtMs = presentation?.occurredAtUnixMs ?? 0
                } else if let ms = presentation?.occurredAtUnixMs, ms > 0 {
                    railOccurredAtMs = ms
                }
                if let footer = presentation?.footer { railFooter = footer }
            } else {
                let isProse = isNarrativeProse(msg)
                flushRail(endingAt: offset, followedByProse: isProse, isActivePhase: false)

                if case .system(let id, let text, let isError) = msg {
                    if let label = shortMilestoneLabel(for: text, isError: isError) {
                        milestoneFirstID = milestoneFirstID ?? id
                        milestoneMemberIDs.append(id)
                        milestoneLabels.append(label)
                    } else {
                        flushMilestones()
                        raw.append(RawSegment(
                            id: .message(id),
                            anchorMessageID: id,
                            speaker: .system,
                            kind: .message(offset: offset)
                        ))
                    }
                } else {
                    flushMilestones()
                    let speaker: AgentTurnPlacement.Speaker = {
                        if case .user = msg { return .you }
                        return .minga
                    }()
                    raw.append(RawSegment(
                        id: .message(msg.id),
                        anchorMessageID: msg.id,
                        speaker: speaker,
                        kind: .message(offset: offset),
                        timestamp: presentation?.timestamp,
                        occurredAtUnixMs: presentation?.occurredAtUnixMs ?? 0,
                        turnNumber: speaker == .you ? (presentation?.turnNumber ?? 0) : 0,
                        footer: presentation?.footer
                    ))
                }
            }
            offset += 1
        }

        // Flush any trailing activity rail. If the turn is actively working, this rail is live.
        let hasTrailingRail = railStartOffset != nil
        flushRail(endingAt: offset, followedByProse: false, isActivePhase: showWorkingTail)
        flushMilestones()

        if showWorkingTail, !hasTrailingRail, needsImmediateWorkingPlaceholder(lastMessage: lastMessage) {
            raw.append(RawSegment(
                id: .workingPlaceholder,
                anchorMessageID: 0,
                speaker: .minga,
                kind: .workingPlaceholder
            ))
        }

        var segments: [AgentTranscriptSegment] = []
        segments.reserveCapacity(raw.count)
        var hasSpokenMingaSinceLastYou = false
        var replyFooter: Wire.AgentReplyFooter?
        var replyUsage: AgentTurnUsage?
        var replyOccurredAtMs: UInt64 = 0
        var activeReplyGroupID: AgentTranscriptSegment.ID?
        var previousExchangeOccurredAtMs: UInt64 = 0

        for index in raw.indices {
            let item = raw[index]
            let prevSpeaker = index > 0 ? raw[index - 1].speaker : nil
            let nextSpeaker = index + 1 < raw.count ? raw[index + 1].speaker : nil

            let isExchangeBoundary =
                (item.speaker == .you && index > 0)
                || (item.speaker == .minga && prevSpeaker != .minga && prevSpeaker != .you && index > 0)
            var insertedDivider = false
            if isExchangeBoundary,
               AgentConversationTime.shouldInsertDivider(
                   previousUnixMs: previousExchangeOccurredAtMs,
                   currentUnixMs: item.occurredAtUnixMs,
                   calendar: calendar
               ) {
                segments.append(AgentTranscriptSegment(
                    id: .timeDivider(item.anchorMessageID),
                    kind: .timeDivider(occurredAtUnixMs: item.occurredAtUnixMs),
                    placement: AgentTurnPlacement(speaker: .system, opens: true, closes: true, gap: .betweenExchanges),
                    timestamp: nil,
                    occurredAtUnixMs: item.occurredAtUnixMs,
                    turnNumber: 0,
                    footer: nil,
                    usage: nil,
                    replyGroupID: nil
                ))
                insertedDivider = true
            }

            let gap: AgentTurnPlacement.Gap
            if insertedDivider {
                gap = .withinExchange
            } else if index == 0 {
                gap = .none
            } else {
                switch item.speaker {
                case .system:
                    gap = .withinExchange
                case .you:
                    gap = hasSpokenMingaSinceLastYou ? .betweenExchanges : .withinExchange
                case .minga:
                    gap = prevSpeaker == .minga ? .none : .withinExchange
                }
            }

            let placement: AgentTurnPlacement
            switch item.speaker {
            case .you:
                hasSpokenMingaSinceLastYou = false
                activeReplyGroupID = nil
                if item.occurredAtUnixMs > 0 {
                    previousExchangeOccurredAtMs = item.occurredAtUnixMs
                } else {
                    previousExchangeOccurredAtMs = 0
                }
                placement = AgentTurnPlacement(speaker: .you, opens: true, closes: true, gap: gap)
            case .system:
                activeReplyGroupID = nil
                placement = AgentTurnPlacement(speaker: .system, opens: true, closes: true, gap: gap)
            case .minga:
                hasSpokenMingaSinceLastYou = true
                let opens = prevSpeaker != .minga
                let closes = nextSpeaker != .minga
                if opens {
                    activeReplyGroupID = item.id
                    replyOccurredAtMs = item.occurredAtUnixMs
                } else if item.occurredAtUnixMs > 0 {
                    replyOccurredAtMs = item.occurredAtUnixMs
                }
                if closes, replyOccurredAtMs > 0 {
                    previousExchangeOccurredAtMs = replyOccurredAtMs
                }
                placement = AgentTurnPlacement(
                    speaker: .minga,
                    opens: opens,
                    closes: closes,
                    gap: gap
                )
            }

            if let footer = item.footer { replyFooter = footer }
            if let usage = item.usage { replyUsage = replyUsage.map { $0.adding(usage) } ?? usage }
            let resolvedOccurredAtMs: UInt64 = switch item.speaker {
            case .you: item.occurredAtUnixMs
            case .minga: placement.closes ? replyOccurredAtMs : item.occurredAtUnixMs
            case .system: 0
            }
            segments.append(AgentTranscriptSegment(
                id: item.id,
                kind: item.kind,
                placement: placement,
                timestamp: placement.opens ? item.timestamp : nil,
                occurredAtUnixMs: resolvedOccurredAtMs,
                turnNumber: item.speaker == .you ? item.turnNumber : 0,
                footer: item.speaker == .minga && placement.closes ? replyFooter : nil,
                usage: item.speaker == .minga && placement.closes ? replyUsage : nil,
                replyGroupID: item.speaker == .minga ? activeReplyGroupID : nil
            ))
            if placement.closes {
                replyFooter = nil
                replyUsage = nil
                replyOccurredAtMs = 0
                activeReplyGroupID = nil
            }
        }

        return Result(segments: segments, activeUserID: activeUserID, activeUserText: activeUserText)
    }

    static func shortMilestoneLabel(for text: String, isError: Bool) -> String? {
        guard !isError, !text.contains("\n"), !text.contains("\r") else { return nil }
        var stripped = text.trimmingCharacters(in: .whitespaces)
        while stripped.hasPrefix("──") {
            stripped = String(stripped.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        while stripped.hasSuffix("──") {
            stripped = String(stripped.dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        guard !stripped.isEmpty, stripped.count <= ConversationMetrics.milestoneMaxLength else { return nil }
        return stripped
    }

    private static func isNarrativeProse(_ message: ChatMessageEntry) -> Bool {
        switch message {
        case .assistant, .styledAssistant, .assistantMarkdown:
            return true
        default:
            return false
        }
    }

    private static func needsImmediateWorkingPlaceholder(lastMessage: ChatMessageEntry?) -> Bool {
        guard let lastMessage else { return true }
        switch lastMessage {
        case .assistant, .styledAssistant, .assistantMarkdown, .approvalToolCall:
            return false
        case .thinking(_, _, let collapsed, let durationMs):
            return collapsed || durationMs > 0
        case .toolCall(_, _, _, let status, let isError, _, _, _, _, _, _, _, _, let step),
             .styledToolCall(_, _, _, let status, let isError, _, _, _, _, _, _, _, _, let step):
            return AgentToolCallCard.resolvedState(step: step, status: status, isError: isError) != .working
        case .user, .sentNow, .system, .usage:
            return true
        }
    }
}

private struct AgentScratchNoticeKeyboardHost: NSViewRepresentable {
    let enabled: Bool
    var kind: NativePanelFocusKind = .agentChat
    let focusPolicy: (any EditorFocusControlling)?
    let onActivate: @MainActor () -> Void
    let onFocusChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> AgentScratchNoticeKeyboardResponder {
        let view = AgentScratchNoticeKeyboardResponder()
        view.configure(
            enabled: enabled,
            kind: kind,
            focusPolicy: focusPolicy,
            onActivate: onActivate,
            onFocusChange: onFocusChange
        )
        return view
    }

    func updateNSView(_ nsView: AgentScratchNoticeKeyboardResponder, context: Context) {
        nsView.configure(
            enabled: enabled,
            kind: kind,
            focusPolicy: focusPolicy,
            onActivate: onActivate,
            onFocusChange: onFocusChange
        )
    }

    static func dismantleNSView(_ nsView: AgentScratchNoticeKeyboardResponder, coordinator: ()) {
        nsView.unregisterFromPolicy()
    }
}

@MainActor
package final class AgentScratchNoticeKeyboardResponder: NSView, NativePanelFocusResponder {
    private var enabled = false
    private var panelKind: NativePanelFocusKind = .agentChat
    private weak var focusPolicy: (any EditorFocusControlling)?
    private var onActivate: (@MainActor () -> Void)?
    private var onFocusChange: (@MainActor (Bool) -> Void)?

    override package var acceptsFirstResponder: Bool { enabled }

    package var hasFocusableControls: Bool { enabled }

    func configure(
        enabled: Bool,
        kind: NativePanelFocusKind = .agentChat,
        focusPolicy: (any EditorFocusControlling)?,
        onActivate: @escaping @MainActor () -> Void,
        onFocusChange: @escaping @MainActor (Bool) -> Void
    ) {
        if self.focusPolicy !== focusPolicy || self.panelKind != kind {
            self.focusPolicy?.unregisterNativePanel(self, kind: self.panelKind)
        }
        self.enabled = enabled
        self.panelKind = kind
        self.focusPolicy = focusPolicy
        self.onActivate = onActivate
        self.onFocusChange = onFocusChange
        if enabled {
            focusPolicy?.registerNativePanel(self, kind: kind)
        } else {
            focusPolicy?.unregisterNativePanel(self, kind: kind)
            onFocusChange(false)
        }
    }

    func unregisterFromPolicy() {
        focusPolicy?.unregisterNativePanel(self, kind: panelKind)
        onFocusChange?(false)
    }

    package func enterPanelFocus(fromEnd: Bool) {
        onFocusChange?(true)
    }

    package func exitPanelFocus() {
        onFocusChange?(false)
    }

    override package func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, enabled {
            focusPolicy?.registerNativePanel(self, kind: panelKind)
        } else {
            focusPolicy?.unregisterNativePanel(self, kind: panelKind)
            onFocusChange?(false)
        }
    }

    override package func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if event.keyCode == 97, mods.intersection([.command, .control, .option]).isEmpty {
            _ = focusPolicy?.cycleNativePanelFocus(reverse: mods.contains(.shift))
            return
        }
        if event.keyCode == 53, mods.isEmpty {
            focusPolicy?.returnFocusFromNativePanel()
            return
        }
        if event.keyCode == 48, mods.intersection([.command, .control, .option]).isEmpty {
            return
        }
        if enabled,
           [36, 76, 49].contains(event.keyCode),
           mods.intersection([.shift, .command, .control, .option]).isEmpty {
            let activate = onActivate
            focusPolicy?.returnFocusFromNativePanel()
            activate?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Passive AppKit tracking view anchored to the stationary transcript viewport.
/// Reports window-relative pointer motion so rows scrolling underneath a stationary pointer can be distinguished from deliberate cursor movement.
private struct TranscriptPointerMotionObserver: NSViewRepresentable {
    let onMove: @MainActor (CGPoint) -> Void
    let onExit: @MainActor () -> Void

    func makeNSView(context: Context) -> TranscriptPointerMotionView {
        let view = TranscriptPointerMotionView()
        view.onMove = onMove
        view.onExit = onExit
        return view
    }

    func updateNSView(_ nsView: TranscriptPointerMotionView, context: Context) {
        nsView.onMove = onMove
        nsView.onExit = onExit
    }
}

@MainActor
private final class TranscriptPointerMotionView: NSView {
    var onMove: (@MainActor (CGPoint) -> Void)?
    var onExit: (@MainActor () -> Void)?
    private var trackingArea: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installTrackingArea()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installTrackingArea()
    }

    private func installTrackingArea() {
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onMove?(event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        onExit?()
    }
}
