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
        HStack(spacing: Spacing.sm) {
            if let status = state.status.spineState {
                StateMark(state: status)
                    .frame(width: AgentToolCallCard.markSize, height: AgentToolCallCard.markSize)
                    .accessibilityLabel(status.word)
            }
            Text("Minga")
                .font(Typography.font(.body, weight: focused ? .semibold : .regular))
                .foregroundStyle(theme.roleColor(focused ? .text : .textMuted))
                .fixedSize()
            if !state.title.isEmpty {
                Text(state.title)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(state.title)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.lg)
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

    @State private var isModelHovered: Bool = false
    @State private var isThinkingHovered: Bool = false

    public var body: some View {
        // Every control stays reachable in a narrow pane: the model name truncates first and the thinking menu drops its word.
        ViewThatFits(in: .horizontal) {
            row(compactThinking: false)
            row(compactThinking: true)
        }
        .background { Color.clear.anatomyPart("conversation.controls").accessibilityHidden(true).allowsHitTesting(false) }
    }

    private func row(compactThinking: Bool) -> some View {
        HStack(spacing: Spacing.xs) {
            modelPickerButton
                .layoutPriority(-1)
            if !state.thinkingOptions.isEmpty {
                thinkingLevelMenu(compact: compactThinking)
            }
            overflowMenu
        }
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
            Image(systemName: "ellipsis.circle")
                .font(Typography.font(.emphasis))
                .foregroundStyle(theme.agentMutedFg)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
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

    // MARK: - Model picker

    private var modelPickerButton: some View {
        let modelDisplayName: String = state.displayModel.isEmpty ? "Agent" : state.displayModel

        // A pick during a turn waits for the next model request; the BEAM queues it.
        return Button {
            sendAction?(.executeCommand(name: "agent_pick_model"))
        } label: {
            let hoverFill: Color = isModelHovered ? theme.agentTextFg.opacity(0.06) : Color.clear
            HStack(spacing: Spacing.xs) {
                Text(modelDisplayName)
                    .font(Typography.font(.small, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down")
                    .font(Typography.font(.micro, weight: .semibold))
            }
            .foregroundStyle(theme.agentHeaderFg)
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.xs)
            .background(RoundedRectangle(cornerRadius: Radius.sm).fill(hoverFill))
        }
        .buttonStyle(.plain)
        .help(modelHelp)
        .accessibilityLabel("Agent model")
        .accessibilityValue(modelAccessibilityValue)
        .accessibilityHint("Opens the model picker")
        .accessibilityAddTraits(.isButton)
        .onHover { isModelHovered = $0 }
        .modifier(HeaderControlPointingHandModifier(isEnabled: true))
    }

    /// The provider, the model, how full the context is and the key, so the button itself can stay a short name.
    private var modelHelp: String {
        var lines: [String] = []
        if !state.displayProvider.isEmpty { lines.append(state.displayProvider) }
        lines.append(state.displayModel.isEmpty ? "Agent" : state.displayModel)
        if let usage = state.contextUsage { lines.append(usage.detail.isEmpty ? usage.label : usage.detail) }
        lines.append("Pick model (SPC a S m)")
        return lines.joined(separator: "\n")
    }

    /// Names the provider with the model, in the order a listener needs them.
    private var modelAccessibilityValue: String {
        let model = state.displayModel.isEmpty ? "Agent" : state.displayModel
        return state.displayProvider.isEmpty ? model : "\(model), \(state.displayProvider)"
    }

    // MARK: - Thinking level

    /// Offers the levels the model in use has, as the BEAM names them. A level picked during a
    /// turn waits for the next model request; the BEAM queues it.
    private func thinkingLevelMenu(compact: Bool) -> some View {
        Menu {
            ForEach(state.thinkingOptions, id: \.self) { option in
                Button {
                    sendAction?(.executeCommand(name: "agent_thinking_\(option.level)"))
                } label: {
                    HStack {
                        Text(option.label)
                        if state.thinkingLevel == option.level {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .accessibilityLabel("Set thinking level to \(option.label)")
                .accessibilityHint("Changes the agent thinking level to \(option.label)")
            }
        } label: {
            thinkingLevelLabel(compact: compact)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Pick thinking level (SPC a S t)")
        .accessibilityLabel("Agent thinking level")
        .accessibilityValue(state.thinkingLabel)
        .accessibilityHint("Opens a menu of thinking levels")
        .accessibilityAddTraits(.isButton)
        .onHover { isThinkingHovered = $0 }
        .modifier(HeaderControlPointingHandModifier(isEnabled: true))
    }

    private func thinkingLevelLabel(compact: Bool) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: state.thinkingIconName)
                .font(Typography.font(.small))
            if !compact {
                Text(state.thinkingLabel)
                    .font(Typography.font(.small, weight: .medium))
                    .lineLimit(1)
            }
            Image(systemName: "chevron.down")
                .font(Typography.font(.symbol, weight: .semibold))
        }
        .foregroundStyle(theme.agentHeaderFg.opacity(0.9))
        .padding(.horizontal, Spacing.sm)
        .padding(.vertical, Spacing.xs)
        .background(RoundedRectangle(cornerRadius: Radius.sm).fill(isThinkingHovered ? theme.agentTextFg.opacity(0.06) : Color.clear))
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
