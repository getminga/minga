import SwiftUI
import MingaProtocol

/// App composition injects a placement aperture, never a second text renderer.
public struct AgentPromptSurface: Sendable {
    public let makeAperture: @MainActor @Sendable (CGFloat) -> AnyView

    public init(makeAperture: @escaping @MainActor @Sendable (CGFloat) -> AnyView) {
        self.makeAperture = makeAperture
    }
}

private struct AgentPromptSurfaceKey: EnvironmentKey {
    static let defaultValue: AgentPromptSurface? = nil
}

extension EnvironmentValues {
    public var agentPromptSurface: AgentPromptSurface? {
        get { self[AgentPromptSurfaceKey.self] }
        set { self[AgentPromptSurfaceKey.self] = newValue }
    }
}

struct AgentPromptApertureKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    /// Absence is neutral; a fresh reduction still clears a removed producer.
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty { value = next }
    }
}

public struct AgentPromptView: View {
    public enum Action: Equatable, Sendable {
        case submit(generation: UInt64, offer: UInt64)
        case queue(generation: UInt64, offer: UInt64, followUp: Bool, target: AgentQueueTarget)
        case abort(AgentStopTarget)
        case resume(AgentStopTarget)
        case attachFiles
        case attachments
        case removeDraftSnapshot(offer: UInt64, rowID: UInt64)
        /// Runs a conversation command from the composer's controls (model, thinking, and the overflow menu).
        case executeCommand(String)
        /// Accepts the completion row whose BEAM-authored id this is, as Enter does.
        case acceptCompletion(String)
        /// Triggers an action on the session Changes control (`:edit_timeline` structured list).
        case editTimelineAction(offer: UInt64, actionID: String, rowID: UInt64)
    }

    public init(state: AgentChatState, editTimelineListState: StructuredListState? = nil, isInsertMode: Bool, sendAction: ViewActionHandler<Action>?, maximumHeight: CGFloat = 0) {
        self.state = state
        self.editTimelineListState = editTimelineListState
        self.isInsertMode = isInsertMode
        self.sendAction = sendAction
        self.maximumHeight = maximumHeight
    }
    public let state: AgentChatState
    public let editTimelineListState: StructuredListState?
    @Environment(\.themeColors) private var theme

    public let isInsertMode: Bool
    public let sendAction: ViewActionHandler<Action>?
    public let maximumHeight: CGFloat
    @Environment(\.agentPromptSurface) private var surface
    @State private var measuredHeight: CGFloat = 0
    @State private var capsuleWidth: CGFloat = 0
    @State private var isAttachmentsHovered: Bool = false

    private var maxPopoverWidth: CGFloat? {
        guard capsuleWidth > 0 else { return nil }
        return max(Spacing.panel, capsuleWidth - Spacing.lg)
    }

    private var textHeight: CGFloat {
        guard state.promptRowPitch > 0 else { return ConversationMetrics.composerFallbackRowHeight }
        return CGFloat(max(1, Int(state.promptVisibleRows))) * state.promptRowPitch
    }

    /// Capsule border color: accent when in insert mode, whisper border otherwise.
    private var capsuleBorderColor: Color {
        if isInsertMode { return theme.agentInputBorder.opacity(0.52) }
        return theme.agentTextFg.opacity(0.11)
    }

    public var body: some View {
        promptArea
            // Measured before the popup is attached, so it is the composer's own height.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
            // The completion popup floats over the transcript, its bottom anchored just above the composer's top.
            // An overlay takes no layout space, so opening, narrowing and closing it moves nothing.
            .overlay(alignment: .top) {
                if let completion = state.promptCompletion {
                    AgentPromptCompletionPopup(completion: completion) { id in
                        sendAction?(.acceptCompletion(id))
                    }
                    .conversationColumn()
                    // A zero-height frame pinned to the composer's top edge; the popup hangs upward from it.
                    .frame(height: 0, alignment: .bottom)
                    .offset(y: -Spacing.sm)
                }
            }
    }

    // MARK: - Prompt area

    private var placeholderText: String {
        if state.composerResumeTarget != nil {
            return "Continue, or tell Minga what to do instead"
        }
        if state.composerTurnActive && state.composerHints.contains(where: { $0.action == "send queued now" }) {
            return "Press ↩ again to send the first one now"
        }
        return "Ask Minga"
    }

    /// Persistent default shortcuts omitted below the macOS composer.
    /// `state.composerHints` keeps the full BEAM payload because drop focus recovery still inspects it.
    private static let hiddenDefaultHints: [AgentComposerHint] = [
        AgentComposerHint(keys: "↩", action: "send"),
        AgentComposerHint(keys: "⌥↩", action: "new line"),
        AgentComposerHint(keys: "esc", action: "normal")
    ]

    private var visibleComposerHints: [AgentComposerHint] {
        state.composerHints.filter { !Self.hiddenDefaultHints.contains($0) }
    }

    @ViewBuilder
    private var promptArea: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            promptCapsule
            if !state.pendingModelChange.isEmpty {
                AgentPendingModelChangeNote(label: state.pendingModelChange)
            }
            if let note = state.question?.queueNote, !note.isEmpty {
                Text(note)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.agentSecondaryFg)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(note)
            }
            let hints = visibleComposerHints
            HStack(spacing: Spacing.md) {
                if !hints.isEmpty {
                    AgentComposerHints(hints: hints)
                }
                Spacer(minLength: 0)
                if state.lifecycle == .conversation {
                    Text("Drop images or text files")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.agentMutedFg.opacity(0.65))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityLabel("Drop images or eligible UTF-8 text files onto the conversation to attach")
                        .anatomyPart("conversation.dropHint", text: "Drop images or text files", font: .small)
                }
            }
            .padding(.horizontal, Spacing.hairline)
        }
        .conversationColumn()
        .padding(.top, Spacing.xs)
        .padding(.bottom, Spacing.sm)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Agent prompt")
    }

    private var attachmentsButton: some View {
        Button {
            sendAction?(.attachFiles)
        } label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "paperclip")
                    .font(Typography.font(.emphasis))
                if state.draftAttachmentCount > 0 {
                    Text(state.draftAttachmentCount, format: .number)
                        .font(Typography.font(.body).monospacedDigit())
                }
            }
            .padding(.horizontal, state.draftAttachmentCount > 0 ? Spacing.sm : 0)
            .frame(minWidth: ConversationMetrics.composerControlHeight, minHeight: ConversationMetrics.composerControlHeight, maxHeight: ConversationMetrics.composerControlHeight)
            .background {
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(theme.agentTextFg.opacity(state.draftAttachmentCount > 0 ? (isAttachmentsHovered ? 0.14 : 0.08) : (isAttachmentsHovered ? 0.08 : 0)))
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .foregroundStyle(state.draftAttachmentCount > 0 ? theme.agentInputBorder : theme.agentMutedFg)
        .onHover { isAttachmentsHovered = $0 }
        .contextMenu {
            Button("Attach files…") { sendAction?(.attachFiles) }
            Button("Draft attachments") { sendAction?(.attachments) }
        }
        .help("Attach files… (images or UTF-8 text snapshots). Right-click to inspect draft attachments.")
        .accessibilityLabel("Attach files")
        .accessibilityValue("\(state.draftAttachmentCount) attached")
        .accessibilityHint("Opens the native file chooser to attach images or UTF-8 text snapshots to this draft")
        .anatomyPart("conversation.attachButton")
    }

    @ViewBuilder
    private var draftAttachmentChips: some View {
        if !state.draftAttachmentItems.isEmpty {
            HomeWrapFlowLayout(horizontalSpacing: Spacing.xs, verticalSpacing: Spacing.xs) {
                ForEach(state.draftAttachmentItems) { item in
                    draftSnapshotChip(item)
                }
            }
            .padding(.horizontal, Spacing.lg)
            .padding(.bottom, Spacing.xs)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Attached text snapshots")
            .anatomyPart("conversation.draftSnapshots")
        }
    }

    private func draftSnapshotChip(_ item: AgentDraftAttachmentItem) -> some View {
        let offer = state.draftAttachmentOffer
        return HStack(spacing: Spacing.xs) {
            Image(systemName: "doc.text")
                .font(Typography.font(.caption))
                .foregroundStyle(theme.roleColor(.textMuted))
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            Text("Text snapshot")
                .font(Typography.font(.caption, weight: .semibold))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            Text(item.label)
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(-1)
            Button {
                guard offer > 0 else { return }
                sendAction?(.removeDraftSnapshot(offer: offer, rowID: item.rowID))
            } label: {
                Image(systemName: "xmark")
                    .font(Typography.font(.tiny, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .frame(width: Typography.Step.heading.rawValue, height: Typography.Step.heading.rawValue)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .layoutPriority(1)
            .disabled(offer == 0)
            .help("Remove \(item.label) text snapshot")
            .accessibilityLabel("Remove \(item.label) text snapshot")
            .anatomyPart("conversation.draftSnapshotRemove")
        }
        .padding(.leading, Spacing.sm)
        .padding(.trailing, Spacing.xs)
        .padding(.vertical, Spacing.hairline)
        .background(
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(theme.roleColor(.surfaceRaised))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.sm)
                .strokeBorder(theme.agentTextFg.opacity(0.14), lineWidth: Spacing.pixel)
        )
        .help("\(item.kind.sourceDescription) text snapshot: \(item.label) (\(item.formattedByteSize))")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Text snapshot, \(item.label), \(item.formattedByteSize)")
        .anatomyPart("conversation.draftSnapshotChip", text: item.label, font: .small)
    }

    @ViewBuilder
    private var promptCapsule: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let surface {
                surface.makeAperture(max(0, maximumHeight - measuredHeight + textHeight))
                    .frame(height: textHeight)
                    .overlay(alignment: .topLeading) {
                        if state.prompt.isEmpty {
                            Text(placeholderText)
                                .font(Typography.relative(to: ConversationMetrics.proseFontSize))
                                .foregroundStyle(theme.agentInputPlaceholder)
                                .frame(height: state.promptRowPitch > 0 ? state.promptRowPitch : ConversationMetrics.composerFallbackRowHeight, alignment: .leading)
                                .padding(.leading, state.promptFocused && !isInsertMode ? Spacing.md + Spacing.hairline : (state.promptFocused && isInsertMode ? Spacing.xs : 0))
                                .allowsHitTesting(false)
                        }
                    }
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: AgentPromptApertureKey.self,
                                value: geometry.frame(in: .named("agentChat"))
                            )
                        }
                    }
                    .padding(.horizontal, ConversationMetrics.composerTextPaddingH)
                    .padding(.top, ConversationMetrics.composerTextPaddingTop)
                    .padding(.bottom, ConversationMetrics.composerTextPaddingBottom)
            }

            draftAttachmentChips

            // Quiet controls share the same unified surface below the writing zone:
            // attachments, model selector, and overflow on the left, send and stop buttons on the right.
            HStack(spacing: Spacing.sm) {
                attachmentsButton
                AgentChatControls(state: state, maxPopoverWidth: maxPopoverWidth, sendAction: sendAction.map { send in
                    { (action: AgentChatControls.Action) in
                        switch action {
                        case .executeCommand(let name): send(.executeCommand(name))
                        }
                    }
                })
                Spacer(minLength: 0)
                if let editTimelineListState,
                   editTimelineListState.list.offer != 0,
                   !editTimelineListState.rows.isEmpty {
                    AgentSessionChangesControl(
                        state: editTimelineListState,
                        onAction: sendAction.map { send in
                            { offer, actionID, rowID in
                                send(.editTimelineAction(offer: offer, actionID: actionID, rowID: rowID))
                            }
                        }
                    )
                }
                AgentPromptActionButtons(state: state, sendAction: sendAction)
            }
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, ConversationMetrics.composerControlsPaddingV)
        }
        .backgroundPreferenceValue(AgentPromptApertureKey.self) { aperture in
            GeometryReader { geometry in
                let origin = geometry.frame(in: .named("agentChat")).origin
                Path { path in
                    path.addRoundedRect(
                        in: CGRect(origin: .zero, size: geometry.size),
                        cornerSize: CGSize(width: ConversationMetrics.composerRadius, height: ConversationMetrics.composerRadius)
                    )
                    if !aperture.isEmpty {
                        path.addRect(aperture.offsetBy(dx: -origin.x, dy: -origin.y))
                    }
                }
                // One opaque surface inside the border: the recessed surfaceBar the Metal text aperture draws with.
                // Only the border changes with the mode.
                .fill(theme.roleColor(.surfaceBar), style: FillStyle(eoFill: true))
            }
            .allowsHitTesting(false)
        }
        .overlay(
            RoundedRectangle(cornerRadius: ConversationMetrics.composerRadius)
                .strokeBorder(capsuleBorderColor, lineWidth: 1)
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { capsuleWidth = $0 }
        .background { Color.clear.anatomyPart("conversation.capsule").accessibilityHidden(true).allowsHitTesting(false) }
    }
}

/// The focused composer's visible key hints: the keys, then what they do. They show only while the composer has focus.
struct AgentComposerHints: View {
    let hints: [AgentComposerHint]
    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: Spacing.md) {
            ForEach(Array(hints.enumerated()), id: \.offset) { _, hint in
                HStack(spacing: Spacing.xs) {
                    Text(hint.keys)
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(theme.agentTextFg.opacity(0.58))
                    Text(hint.action)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.agentMutedFg.opacity(0.75))
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.hairline)
        .lineLimit(1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Composer keys")
    }
}

/// The same controls occupy the same positions as a turn starts and settles.
struct AgentPromptActionButtons: View {
    let state: AgentChatState
    let sendAction: ViewActionHandler<AgentPromptView.Action>?
    @Environment(\.themeColors) private var theme

    var body: some View {
        let active = state.composerTurnActive
        let hasDraft = state.promptPresentation != 0 && !state.prompt.isEmpty
        let queue = active && hasDraft ? state.queueTarget : nil
        let stop = active ? state.stopTarget : nil
        let resume = state.composerResumeTarget
        // Send waits for a live conversation; while the session starts the draft
        // is kept and the "Starting Agent" notice explains why.
        let sendable = hasDraft && !active && state.lifecycle == .conversation
        let waitingForQuestion = state.question != nil
        // While Minga works, Send queues the draft for after the turn, as ↩ does; a clarification
        // the agent is waiting on reads the draft as soon as it is sent, so there it goes now.
        let generation = state.promptPresentation
        let offer = state.draftAttachmentOffer
        let submitAction: AgentPromptView.Action? = if waitingForQuestion {
            queue.map { .queue(generation: generation, offer: offer, followUp: false, target: $0) }
        } else if active {
            queue.map { .queue(generation: generation, offer: offer, followUp: true, target: $0) }
        } else {
            sendable ? .submit(generation: generation, offer: offer) : nil
        }
        let sendHelp = active && !waitingForQuestion
            ? "Queue for after this turn (↩); send now (⌃↩)"
            : "Send (↩)"

        HStack(spacing: Spacing.sm) {
            if let resume {
                circleButton("Continue", icon: "play.fill", help: "Continue the stopped reply (↩)", fill: theme.agentInputBorder, foreground: theme.editorBg, action: .resume(resume))
            } else if !active || hasDraft {
                let fill = submitAction == nil ? theme.agentTextFg.opacity(0.06) : theme.agentInputBorder
                let fg = submitAction == nil ? theme.roleColor(.textMuted) : theme.editorBg
                circleButton("Send", icon: "arrow.up", help: sendHelp, fill: fill, foreground: fg, action: submitAction)
            }
            if resume == nil && state.status.spineState != .stopped && active {
                if state.stopping {
                    stoppingButton
                } else {
                    circleButton("Stop", icon: "stop.fill", iconSize: Typography.Step.caption.rawValue, help: "Stop (⌘.)", fill: theme.agentTextFg.opacity(0.10), foreground: theme.roleColor(.failure), action: stop.map(AgentPromptView.Action.abort))
                }
            }
        }
    }

    private var stoppingButton: some View {
        Button {} label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "stop.fill")
                    .font(Typography.relative(to: Typography.Step.caption.rawValue, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.textMuted))
                Text("Stopping...")
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, Spacing.sm)
            .frame(height: ConversationMetrics.sendButtonSize)
            .background(Capsule().fill(theme.agentTextFg.opacity(0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(AgentComposerButtonStyle())
        .disabled(true)
        .accessibilityLabel("Stopping...")
        .help("Stopping...")
    }

    // Icon buttons: the tooltip names the action and its key, and VoiceOver reads the action.
    private func circleButton(_ label: String, icon: String, iconSize: CGFloat = Typography.Step.body.rawValue, help: String, fill: Color, foreground: Color, action: AgentPromptView.Action?) -> some View {
        Button {
            if let action { sendAction?(action) }
        } label: {
            Image(systemName: icon)
                .font(Typography.relative(to: iconSize, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: ConversationMetrics.sendButtonSize, height: ConversationMetrics.sendButtonSize)
                .background(Circle().fill(fill))
                .contentShape(Circle())
        }
        .buttonStyle(AgentComposerButtonStyle())
        .disabled(action == nil)
        .accessibilityLabel(label)
        .help(help)
    }
}

/// Preserves explicit foreground and fill contrast on disabled composer buttons instead of applying SwiftUI's extra plain-button disabled alpha multiplier.
private struct AgentComposerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

extension AgentChatState {
    /// Whether Minga's turn is running, as the composer decides it for both its placeholder and its controls.
    var composerTurnActive: Bool {
        status.spineState != .stopped && (status.hasActiveTurn || stopTarget != nil)
    }

    /// The stopped request Continue resumes. Only offered when no turn is running in a live conversation.
    var composerResumeTarget: AgentStopTarget? {
        !composerTurnActive && lifecycle == .conversation ? continueTarget : nil
    }
}
