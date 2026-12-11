import SwiftUI

/// The conversation pane's one-row label, drawn in the row the BEAM reserves above the conversation while another
/// window is beside it (ADR-0009). Like a file pane's label it is a name, not a second modeline: Minga's state mark,
/// "Minga" and the conversation's goal, on the soft fill every pane label shares, tinted while the conversation has focus.
/// A conversation that fills the window has no label and no header at all.
public struct AgentPaneLabelView: View {
    public init(state: AgentChatState) {
        self.state = state
    }
    public let state: AgentChatState
    @Environment(\.themeColors) private var theme

    private var focused: Bool { state.paneLabel == .focused }

    public var body: some View {
        HStack(spacing: Spacing.md) {
            if let status = state.status.spineState {
                StateMark(state: status)
                    .frame(width: ConversationMetrics.paneLabelMarkSize, height: ConversationMetrics.paneLabelMarkSize)
                    .accessibilityLabel(status.word)
            }
            Text("Minga")
                .font(Typography.font(.emphasis, weight: focused ? .semibold : .regular))
                .foregroundStyle(theme.roleColor(focused ? .text : .textMuted))
                .fixedSize()
            if !state.title.isEmpty {
                Text(state.title)
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(state.title)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, ConversationMetrics.outerInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background { AgentPaneLabelFill(focused: focused) }
        .background { Color.clear.anatomyPart("conversation.header").accessibilityHidden(true).allowsHitTesting(false) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(state.title.isEmpty ? "Minga" : "Minga, \(state.title)")
    }
}

/// The soft fill under every pane label: the bar surface, tinted with the focus role on the focused pane. There is no
/// rule under it, so the label and the pane beside it are told apart by their fills.
struct AgentPaneLabelFill: View {
    let focused: Bool
    @Environment(\.themeColors) private var theme

    var body: some View {
        ZStack {
            theme.roleColor(.surface)
            if focused {
                theme.roleColor(.focus).opacity(PaneLabelMetrics.focusTint)
            } else {
                theme.roleColor(.surfaceBar)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The conversation's model, thinking and command controls, at the composer's foot. They sit with the prompt rather
/// than in a header, so a conversation that fills the window needs no header, and beside a file its label stays a name.
public struct AgentChatControls: View {
    public enum Action: Equatable, Sendable {
        case executeCommand(name: String)
    }

    public init(state: AgentChatState, sendAction: ViewActionHandler<Action>?) {
        self.state = state
        self.sendAction = sendAction
    }
    public let state: AgentChatState
    public let sendAction: ViewActionHandler<Action>?
    @Environment(\.themeColors) private var theme
    @Environment(\.motionPaused) private var motionPaused

    @State private var isModelHovered: Bool = false
    @State private var isOverflowHovered: Bool = false
    @State private var showModelPopover: Bool = false
    @State private var hoverTask: Task<Void, Never>?

    public var body: some View {
        // Every control stays reachable in a narrow pane: the model pill truncates first.
        HStack(spacing: Spacing.sm) {
            modelPill
                .layoutPriority(-1)
            overflowMenu
        }
        .background { Color.clear.anatomyPart("conversation.controls").accessibilityHidden(true).allowsHitTesting(false) }
    }

    private var overflowMenu: some View {
        Menu {
            ForEach(HeaderCommand.allCases, id: \.self) { command in
                Button {
                    send(command)
                } label: {
                    Label(command.title, systemImage: command.systemImage)
                }
                .accessibilityLabel(command.accessibilityLabel)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(Typography.font(.body, weight: .medium))
                .foregroundStyle(theme.agentMutedFg)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: ConversationMetrics.composerControlHeight, height: ConversationMetrics.composerControlHeight)
        .background(Circle().fill(theme.agentTextFg.opacity(isOverflowHovered ? 0.08 : 0)))
        .contentShape(Circle())
        .onHover { isOverflowHovered = $0 }
        .modifier(HeaderControlPointingHandModifier(isEnabled: true))
        .help("More Agent actions: tasks, queue, history, keys, close")
        .accessibilityLabel("More Agent actions")
    }

    private func send(_ command: HeaderCommand) {
        sendAction?(.executeCommand(name: command.rawValue))
    }

    /// The commands the overflow menu offers, each with its key in its tooltip.
    enum HeaderCommand: String, CaseIterable {
        case checklist = "agent_checklist"
        case queuedInputs = "agent_queued_inputs"
        case retainedHistory = "agent_retained_history"
        case help = "agent_toggle_help"
        case close = "agent_close"

        var title: String {
            switch self {
            case .checklist: "Tasks"
            case .queuedInputs: "Queued Inputs"
            case .retainedHistory: "Retained History"
            case .help: "Keyboard Shortcuts"
            case .close: "Close"
            }
        }

        var systemImage: String {
            switch self {
            case .checklist: "checklist"
            case .queuedInputs: "list.bullet.rectangle"
            case .retainedHistory: "clock.arrow.circlepath"
            case .help: "questionmark.circle"
            case .close: "xmark"
            }
        }

        var help: String {
            switch self {
            case .checklist: "Inspect Agent checklist (SPC a S k)"
            case .queuedInputs: "Inspect queued Agent inputs (SPC a q q)"
            case .retainedHistory: "Read retained messages (SPC a S H)"
            case .help: "Keyboard shortcuts (?)"
            case .close: "Close conversation (q)"
            }
        }

        /// Extra VoiceOver context, kept identical across the full, icon and compact rows.
        var accessibilityHint: String {
            switch self {
            case .help: "Shows keybinding cheatsheet"
            case .checklist, .queuedInputs, .retainedHistory, .close: ""
            }
        }

        var accessibilityLabel: String {
            switch self {
            case .checklist: "Agent checklist"
            case .queuedInputs: "Queued Agent inputs"
            case .retainedHistory: "Retained Agent history"
            case .help: "Agent help"
            case .close: "Close conversation"
            }
        }
    }

    // MARK: - Model pill

    /// The one model control: the model's short name and its thinking level ("Sonnet 5 · Low"), as the BEAM writes it.
    /// Clicking it lists the models grouped by provider; each opens its thinking levels, and choosing one sets both.
    private var pillLabel: String {
        if !state.modelPill.isEmpty { return state.modelPill }
        return state.displayModel.isEmpty ? "Agent" : state.displayModel
    }

    private var pillAttributedLabel: AttributedString {
        var result = AttributedString(pillLabel)
        result.font = Typography.font(.body, weight: .medium)
        result.foregroundColor = theme.agentTextFg
        if let range = result.range(of: " · ") {
            let suffix = range.lowerBound..<result.endIndex
            result[suffix].font = Typography.font(.body)
            result[suffix].foregroundColor = theme.agentMutedFg
        }
        return result
    }

    private var modelPill: some View {
        // A pick during a turn waits for the next model request; the BEAM queues it.
        Button {
            hoverTask?.cancel()
            hoverTask = nil
            showModelPopover = false
            sendAction?(.executeCommand(name: "agent_pick_model"))
        } label: {
            HStack(spacing: ConversationMetrics.pillContentGap) {
                Image(systemName: "cpu")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.agentMutedFg)
                Text(pillAttributedLabel)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(Typography.font(.micro, weight: .semibold))
                    .foregroundStyle(theme.agentMutedFg.opacity(0.8))
            }
            .padding(.horizontal, ConversationMetrics.composerPillPaddingH)
            .frame(height: ConversationMetrics.composerControlHeight)
            .background(Capsule().fill(theme.agentTextFg.opacity(isModelHovered ? 0.14 : 0.08)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Agent model")
        .accessibilityValue(modelAccessibilityValue)
        .accessibilityHint("Lists the models by provider, each with its thinking levels (SPC a S m, SPC a S t)")
        .accessibilityAddTraits(.isButton)
        .onHover { hovering in
            isModelHovered = hovering
            hoverTask?.cancel()
            hoverTask = nil
            if hovering && !motionPaused {
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled, isModelHovered else { return }
                    showModelPopover = true
                }
            } else if !hovering {
                showModelPopover = false
            }
        }
        .onDisappear {
            hoverTask?.cancel()
            hoverTask = nil
            showModelPopover = false
        }
        .popover(isPresented: $showModelPopover, arrowEdge: .top) {
            AgentModelHoverCard(state: state)
                .environment(\.themeColors, theme)
        }
        .modifier(HeaderControlPointingHandModifier(isEnabled: true))
    }

    /// The provider, the full model name, the thinking level, how full the context is and the keys, so the pill itself can stay short.
    var modelHelp: String {
        var lines: [String] = []
        if !state.displayProvider.isEmpty { lines.append("Provider: \(state.displayProvider)") }
        lines.append("Model: \(state.displayModel.isEmpty ? "Agent" : state.displayModel)")
        if !state.thinkingOptions.isEmpty || !state.thinkingLevel.isEmpty { lines.append("Thinking: \(state.thinkingLabel)") }
        if let usage = state.contextUsage { lines.append("Context: \(usage.detail.isEmpty ? usage.label : usage.detail)") }
        lines.append("SPC a S m model · SPC a S t thinking")
        return lines.joined(separator: "\n")
    }

    /// Names the model, its level and the provider, in the order a listener needs them.
    private var modelAccessibilityValue: String {
        let model = pillLabel
        return state.displayProvider.isEmpty ? model : "\(model), \(state.displayProvider)"
    }

    // MARK: - Helpers

    private struct HeaderControlPointingHandModifier: ViewModifier {
        let isEnabled: Bool
        @State private var isHovered = false
        @State private var didPushCursor = false

        func body(content: Content) -> some View {
            content
                .onHover { hovering in
                    isHovered = hovering
                    syncCursor()
                }
                .onChange(of: isEnabled) { _, _ in
                    syncCursor()
                }
                .onDisappear {
                    popCursorIfNeeded()
                }
        }

        private func syncCursor() {
            let shouldPush = isHovered && isEnabled

            if shouldPush && !didPushCursor {
                NSCursor.pointingHand.push()
                didPushCursor = true
            } else if !shouldPush && didPushCursor {
                popCursorIfNeeded()
            }
        }

        private func popCursorIfNeeded() {
            if didPushCursor {
                NSCursor.pop()
                didPushCursor = false
            }
        }
    }
}

/// What the next model request will use, while a change made during a turn waits for it, under the composer's controls.
/// The model and thinking controls keep showing what is in use now.
struct AgentPendingModelChangeNote: View {
    let label: String
    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "arrow.turn.down.right")
                .font(Typography.font(.micro, weight: .semibold))
                .accessibilityHidden(true)
            Text(label)
                .font(Typography.font(.small))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .foregroundStyle(theme.agentSecondaryFg)
        .help(label)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
    }
}

/// Structured themed hover card shown over the composer's model pill (Chrome_Chat_States, "Hover").
struct AgentModelHoverCard: View {
    let state: AgentChatState
    @Environment(\.themeColors) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !state.displayProvider.isEmpty {
                detailRow(label: "Provider", value: state.displayProvider)
            }
            detailRow(label: "Model", value: state.displayModel.isEmpty ? "Agent" : state.displayModel)
            if !state.thinkingOptions.isEmpty || !state.thinkingLevel.isEmpty {
                detailRow(label: "Thinking", value: state.thinkingLabel)
            }
            if let usage = state.contextUsage {
                detailRow(label: "Context", value: usage.detail.isEmpty ? usage.label : usage.detail)
            }

            Rectangle()
                .fill(theme.popupBorder.opacity(0.45))
                .frame(height: Spacing.pixel)
                .padding(.top, Spacing.sm)

            HStack(spacing: Spacing.lg) {
                keyHint("SPC a S m", action: "model")
                keyHint("SPC a S t", action: "thinking")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.md)
            .padding(.top, Spacing.md)
            .padding(.bottom, Spacing.pixel)
        }
        .padding(Spacing.md)
        .frame(minWidth: ConversationMetrics.hoverCardWidth, alignment: .leading)
        .background(theme.popupBg)
        .clipShape(RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius)
                .strokeBorder(theme.popupBorder, lineWidth: Spacing.pixel)
        )
    }

    private func detailRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: ConversationMetrics.completionColumnGap) {
            Text(label)
                .font(Typography.font(.emphasis))
                .foregroundStyle(theme.popupMutedFg)
                .frame(width: ConversationMetrics.hoverLabelWidth, alignment: .leading)
            Text(value)
                .font(Typography.font(.emphasis))
                .foregroundStyle(theme.popupFg)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, ConversationMetrics.hoverRowPaddingV)
    }

    private func keyHint(_ key: String, action: String) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(key)
                .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.accent)
            Text(action)
                .font(Typography.font(.body))
                .foregroundStyle(theme.popupSecondaryFg)
        }
    }
}
