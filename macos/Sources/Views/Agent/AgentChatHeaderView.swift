import MingaProtocol
import SwiftUI

/// The conversation's model, thinking and command controls, at the composer's foot. They sit with the prompt rather
/// than in a header, so a conversation that fills the window needs no header, and beside a file its label stays a name.
public struct AgentChatControls: View {
    public enum Action: Equatable, Sendable {
        case executeCommand(name: String)
    }

    public init(state: AgentChatState, maxPopoverWidth: CGFloat? = nil, sendAction: ViewActionHandler<Action>?) {
        self.state = state
        self.maxPopoverWidth = maxPopoverWidth
        self.sendAction = sendAction
    }
    public let state: AgentChatState
    public let maxPopoverWidth: CGFloat?
    public let sendAction: ViewActionHandler<Action>?
    @Environment(\.themeColors) private var theme
    @Environment(\.motionPaused) private var motionPaused
    @Environment(\.editorFocusPolicy) private var editorFocusPolicy

    @State private var isModelHovered: Bool = false
    @State private var isModelPillFocused: Bool = false
    @State private var isPressureHovered: Bool = false
    @State private var isOverflowHovered: Bool = false
    @State private var showModelPopover: Bool = false
    @State private var hoverTask: Task<Void, Never>?

    public var body: some View {
        // Same placement as Home: working-folder badge sits before the model selector, never next to Send.
        // The model pill truncates before the folder kind so Scratch / Project / Folder stays legible at narrow widths.
        HStack(spacing: Spacing.sm) {
            if let folder = state.workingFolder {
                AgentWorkingFolderBadge(
                    state: state,
                    folder: folder,
                    maxPopoverWidth: maxPopoverWidth,
                    onMoveToProject: sendAction.map { send in
                        { send(.executeCommand(name: "agent_move_to_project")) }
                    },
                    onOpenPopover: { showModelPopover = false }
                )
                .layoutPriority(1)
            }
            modelPill
                .layoutPriority(-1)
            if let routing = state.modelRouting,
               routing.contextPressureHigh,
               let percent = routing.contextPressurePercent {
                contextPressureCue(percent: percent, hint: routing.sessionDetailsHint)
                    .layoutPriority(1)
            }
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
        .modifier(AgentHeaderControlPointingHandModifier(isEnabled: true))
        .help("More Agent actions: draft attachments, tasks, queue, history, session details, move to project, keys, close")
        .accessibilityLabel("More Agent actions")
    }

    private func send(_ command: HeaderCommand) {
        sendAction?(.executeCommand(name: command.rawValue))
    }

    /// The commands the overflow menu offers, each with its key in its tooltip.
    enum HeaderCommand: String, CaseIterable {
        case draftAttachments = "agent_draft_attachments"
        case checklist = "agent_checklist"
        case queuedInputs = "agent_queued_inputs"
        case retainedHistory = "agent_retained_history"
        case sessionDetails = "agent_session_details"
        case moveToProject = "agent_move_to_project"
        case help = "agent_toggle_help"
        case close = "agent_close"

        var title: String {
            switch self {
            case .draftAttachments: "Draft Attachments"
            case .checklist: "Tasks"
            case .queuedInputs: "Queued Inputs"
            case .retainedHistory: "Retained History"
            case .sessionDetails: "Session Details"
            case .moveToProject: "Move to Project…"
            case .help: "Keyboard Shortcuts"
            case .close: "Close"
            }
        }

        var systemImage: String {
            switch self {
            case .draftAttachments: "paperclip"
            case .checklist: "checklist"
            case .queuedInputs: "list.bullet.rectangle"
            case .retainedHistory: "clock.arrow.circlepath"
            case .sessionDetails: "chart.bar.doc.horizontal"
            case .moveToProject: "folder.badge.plus"
            case .help: "questionmark.circle"
            case .close: "xmark"
            }
        }

        var help: String {
            switch self {
            case .draftAttachments: "Inspect and remove draft attachments (SPC a x l)"
            case .checklist: "Inspect Agent checklist (SPC m k)"
            case .queuedInputs: "Inspect queued Agent inputs (SPC m q)"
            case .retainedHistory: "Read retained messages (SPC m h)"
            case .sessionDetails: "Inspect session usage, cost, and context budget (SPC m u)"
            case .moveToProject: "Move chat to project (SPC m p)"
            case .help: "Keyboard shortcuts (?)"
            case .close: "Close conversation (q)"
            }
        }

        /// Extra VoiceOver context, kept identical across the full, icon and compact rows.
        var accessibilityHint: String {
            switch self {
            case .help: "Shows keybinding cheatsheet"
            case .draftAttachments, .checklist, .queuedInputs, .retainedHistory, .sessionDetails, .moveToProject, .close: ""
            }
        }

        var accessibilityLabel: String {
            switch self {
            case .draftAttachments: "Draft attachments"
            case .checklist: "Agent checklist"
            case .queuedInputs: "Queued Agent inputs"
            case .retainedHistory: "Retained Agent history"
            case .sessionDetails: "Session Details"
            case .moveToProject: "Move to Project"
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
        result.foregroundColor = theme.agentSecondaryFg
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
            HStack(spacing: Spacing.sm) {
                Image(systemName: "cpu")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.agentMutedFg)
                HStack(alignment: .center, spacing: Spacing.xs) {
                    Text(pillAttributedLabel)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(Typography.font(.micro, weight: .semibold))
                        .foregroundStyle(theme.agentMutedFg.opacity(0.8))
                        .offset(y: -Spacing.pixel)
                }
            }
            .padding(.horizontal, ConversationMetrics.composerPillPaddingH)
            .frame(height: ConversationMetrics.composerControlHeight)
            .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentTextFg.opacity(isModelHovered ? 0.08 : 0)))
            .overlay {
                if isModelPillFocused {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .strokeBorder(theme.roleColor(.focus), lineWidth: Spacing.hairline)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Agent model")
        .accessibilityValue(modelAccessibilityValue)
        .accessibilityHint("Lists the models by provider, each with its thinking levels (SPC m m, SPC m t). Inspect route details with F6 then K.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Inspect model route and capabilities") {
            hoverTask?.cancel()
            hoverTask = nil
            showModelPopover.toggle()
        }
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
            AgentModelHoverCard(
                state: state,
                sendAction: sendAction,
                onOpenSessionDetails: sendAction.map { handler in
                    {
                        showModelPopover = false
                        handler(.executeCommand(name: "agent_session_details"))
                    }
                }
            )
            .environment(\.themeColors, theme)
            .onExitCommand {
                showModelPopover = false
            }
        }
        .background {
            AgentModelPillKeyboardHost(
                enabled: true,
                popoverOpen: showModelPopover,
                focusPolicy: editorFocusPolicy,
                onTogglePopover: {
                    hoverTask?.cancel()
                    hoverTask = nil
                    showModelPopover.toggle()
                },
                onClosePopover: {
                    showModelPopover = false
                },
                onPickModel: {
                    showModelPopover = false
                    sendAction?(.executeCommand(name: "agent_pick_model"))
                },
                onFocusChange: { focused in
                    if isModelPillFocused != focused {
                        isModelPillFocused = focused
                    }
                }
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .modifier(AgentHeaderControlPointingHandModifier(isEnabled: true))
    }

    private func contextPressureCue(percent: UInt8, hint: String) -> some View {
        let tint = theme.roleColor(.warning)
        let hintSuffix = hint.isEmpty ? "" : " (\(hint))"
        return Button {
            showModelPopover = false
            sendAction?(.executeCommand(name: "agent_session_details"))
        } label: {
            Text("\(percent)%")
                .font(Typography.font(.small, weight: .medium, design: .monospaced))
                .foregroundStyle(tint)
                .padding(.horizontal, Spacing.sm)
                .frame(height: ConversationMetrics.composerControlHeight)
                .background(
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(tint.opacity(isPressureHovered ? HomeMetrics.attentionRowBorderOpacity * 0.45 : HomeMetrics.dialogInfoFillOpacity))
                )
                .overlay {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .strokeBorder(tint.opacity(HomeMetrics.attentionRowBorderOpacity), lineWidth: Spacing.pixel)
                }
                .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
        }
        .buttonStyle(.plain)
        .onHover { isPressureHovered = $0 }
        .modifier(AgentHeaderControlPointingHandModifier(isEnabled: true))
        .help("Context \(percent)% full. Inspect Session Details\(hintSuffix)")
        .accessibilityLabel("Context pressure \(percent) percent")
        .accessibilityHint("Opens Session Details\(hintSuffix)")
        .anatomyPart("conversation.contextPressure", text: "\(percent)%", font: .small)
    }

    /// The provider, the full model name, the thinking level, how full the context is and the keys, so the pill itself can stay short.
    var modelHelp: String {
        var lines: [String] = []
        if !state.displayProvider.isEmpty { lines.append("Provider: \(state.displayProvider)") }
        lines.append("Model: \(state.displayModel.isEmpty ? "Agent" : state.displayModel)")
        if !state.thinkingOptions.isEmpty || !state.thinkingLevel.isEmpty { lines.append("Thinking: \(state.thinkingLabel)") }
        if let usage = state.contextUsage { lines.append("Context: \(usage.detail.isEmpty ? usage.label : usage.detail)") }
        lines.append("SPC m m model · SPC m t thinking")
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

        func body(content: Content) -> some View {
            content.modifier(AgentHeaderControlPointingHandModifier(isEnabled: isEnabled))
        }
    }
}

/// Shared pointing-hand hover modifier for chat composer controls.
private struct AgentHeaderControlPointingHandModifier: ViewModifier {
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

private struct StoryboardWorkingFolderPopoverOpenKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    package var storyboardWorkingFolderPopoverOpen: Bool {
        get { self[StoryboardWorkingFolderPopoverOpenKey.self] }
        set { self[StoryboardWorkingFolderPopoverOpenKey.self] = newValue }
    }
}

/// Persistent working-folder and remote-host badge, shared by the active composer and disconnected chats where the prompt is hidden.
public struct AgentWorkingFolderBadge: View {
    public let state: AgentChatState
    public let folder: AgentWorkingFolder
    public let maxPopoverWidth: CGFloat?
    public let onMoveToProject: (() -> Void)?
    public var onOpenPopover: (() -> Void)?

    @Environment(\.themeColors) private var theme
    @Environment(\.editorFocusPolicy) private var editorFocusPolicy
    @Environment(\.storyboardWorkingFolderPopoverOpen) private var storyboardPopoverOpen
    @State private var isFolderHovered: Bool = false
    @State private var isFolderFocused: Bool = false
    @State private var showFolderPopover: Bool = false

    public init(
        state: AgentChatState,
        folder: AgentWorkingFolder,
        maxPopoverWidth: CGFloat? = nil,
        onMoveToProject: (() -> Void)?,
        onOpenPopover: (() -> Void)? = nil
    ) {
        self.state = state
        self.folder = folder
        self.maxPopoverWidth = maxPopoverWidth
        self.onMoveToProject = onMoveToProject
        self.onOpenPopover = onOpenPopover
    }

    private var resolvedPopoverMaxWidth: CGFloat {
        guard let maxPopoverWidth, maxPopoverWidth > 0 else {
            return ConversationMetrics.workingFolderPopoverWidth
        }
        return min(ConversationMetrics.workingFolderPopoverWidth, maxPopoverWidth)
    }

    public var body: some View {
        let isScratch = folder.kind == .scratch
        let isRemoteAlert = folder.isRemote && folder.remoteStatus != .connected
        let tint: Color = switch (isRemoteAlert, folder.kind) {
        case (true, _):
            folder.remoteStatus == .ended ? theme.roleColor(.textMuted) : theme.roleColor(.warning)
        case (false, .scratch):
            theme.roleColor(.textMuted)
        case (false, .project), (false, .folder):
            theme.roleColor(.focus)
        case (false, .unavailable):
            theme.roleColor(.warning)
        }
        let textColor: Color = switch (isRemoteAlert, folder.kind) {
        case (true, _):
            folder.remoteStatus == .ended ? theme.roleColor(.textMuted) : theme.roleColor(.warning)
        case (false, .scratch):
            theme.roleColor(.text)
        case (false, .project), (false, .folder):
            theme.roleColor(.focus)
        case (false, .unavailable):
            theme.roleColor(.warning)
        }
        let iconName: String = switch (folder.isRemote, folder.kind) {
        case (true, _): "server.rack"
        case (false, .scratch): "doc"
        case (false, .project), (false, .folder): "folder"
        case (false, .unavailable): "exclamationmark.triangle"
        }
        let useDashedBorder = isScratch && !isRemoteAlert

        Button {
            onOpenPopover?()
            showFolderPopover.toggle()
        } label: {
            HStack(spacing: Spacing.sm) {
                Image(systemName: iconName)
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                HStack(spacing: 0) {
                    Text(folder.kindPrefix)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(textColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let name = folder.nameSuffix {
                        Text(" · \(name)")
                            .font(Typography.font(.body, weight: .medium))
                            .foregroundStyle(textColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if let remoteSummary = folder.remoteSummary {
                        Text(" · \(remoteSummary)")
                            .font(Typography.font(.small, weight: .medium))
                            .foregroundStyle(isRemoteAlert ? textColor : theme.agentMutedFg)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .padding(.horizontal, Spacing.md)
            .frame(height: ConversationMetrics.composerControlHeight)
            .background {
                if !useDashedBorder {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(tint.opacity(isFolderHovered ? HomeMetrics.attentionRowBorderOpacity * 0.45 : HomeMetrics.dialogInfoFillOpacity))
                } else if isFolderHovered {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(theme.agentTextFg.opacity(0.06))
                }
            }
            .overlay {
                if isFolderFocused {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .strokeBorder(theme.roleColor(.focus), lineWidth: Spacing.hairline)
                } else if useDashedBorder {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .strokeBorder(
                            theme.roleColor(.border).opacity(HomeMetrics.dashedBorderOpacity),
                            style: StrokeStyle(lineWidth: Spacing.pixel, dash: [3, 2])
                        )
                } else {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .strokeBorder(tint.opacity(HomeMetrics.attentionRowBorderOpacity), lineWidth: Spacing.pixel)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
        }
        .buttonStyle(.plain)
        .onHover { isFolderHovered = $0 }
        .onChange(of: state.workingFolder) { _, next in
            if next == nil { showFolderPopover = false }
        }
        .onAppear {
            if storyboardPopoverOpen {
                showFolderPopover = true
            }
        }
        .onChange(of: storyboardPopoverOpen) { _, open in
            if open { showFolderPopover = true }
        }
        .popover(isPresented: $showFolderPopover, arrowEdge: .top) {
            AgentWorkingFolderPopover(
                folder: folder,
                maxWidth: resolvedPopoverMaxWidth,
                onMoveToProject: {
                    showFolderPopover = false
                    onMoveToProject?()
                }
            )
            .environment(\.themeColors, theme)
            .presentationBackground(theme.popupBg)
            .onExitCommand {
                showFolderPopover = false
            }
        }
        .background {
            AgentWorkingFolderKeyboardHost(
                enabled: true,
                popoverOpen: showFolderPopover,
                canMove: folder.canMove && onMoveToProject != nil,
                focusPolicy: editorFocusPolicy,
                onOpenPopover: {
                    onOpenPopover?()
                    showFolderPopover = true
                },
                onClosePopover: {
                    showFolderPopover = false
                },
                onMoveToProject: {
                    showFolderPopover = false
                    onMoveToProject?()
                },
                onFocusChange: { focused in
                    if isFolderFocused != focused {
                        isFolderFocused = focused
                    }
                }
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .help(folder.tooltipText)
        .accessibilityLabel(folder.isRemote ? "Working folder, remote" : "Working folder")
        .accessibilityValue(folder.accessibilityValue)
        .accessibilityHint(
            folder.canMove
                ? "Opens full folder path and Move chat to project (SPC m p)"
                : "Opens full folder path and working folder details"
        )
        .accessibilityAddTraits(.isButton)
        .modifier(AgentHeaderControlPointingHandModifier(isEnabled: true))
        .anatomyPart("conversation.workingFolder", text: folder.label, font: .body)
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
    var sendAction: ViewActionHandler<AgentChatControls.Action>? = nil
    var onOpenSessionDetails: (@MainActor () -> Void)? = nil
    @Environment(\.themeColors) private var theme

    private var usageKeyHint: String {
        guard let routing = state.modelRouting else { return "SPC m u" }
        return routing.sessionDetailsHint
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !state.displayProvider.isEmpty {
                detailRow(label: "Provider", value: state.displayProvider)
            }
            detailRow(label: "Model", value: state.displayModel.isEmpty ? "Agent" : state.displayModel)
            if !state.thinkingOptions.isEmpty || !state.thinkingLevel.isEmpty {
                detailRow(label: "Thinking", value: state.thinkingLabel)
            }
            if let routing = state.modelRouting {
                detailRow(label: "Route", value: routing.routeLabel)
                detailRow(label: "Credential", value: routing.credentialProfile)
                detailRow(label: "Capabilities", value: routing.capabilitiesLabel)
            }
            if let usage = state.contextUsage {
                detailRow(label: "Context", value: usage.detail.isEmpty ? usage.label : usage.detail)
            }

            Rectangle()
                .fill(theme.popupBorder.opacity(0.45))
                .frame(height: Spacing.pixel)
                .padding(.top, Spacing.sm)

            HStack(spacing: Spacing.lg) {
                keyHint("SPC m m", action: "model")
                keyHint("SPC m t", action: "thinking")
                if let onOpenSessionDetails {
                    Button(action: onOpenSessionDetails) {
                        usageActionLabel
                    }
                    .buttonStyle(.plain)
                    .modifier(AgentHeaderControlPointingHandModifier(isEnabled: true))
                } else if let sendAction {
                    Button {
                        sendAction(.executeCommand(name: "agent_session_details"))
                    } label: {
                        usageActionLabel
                    }
                    .buttonStyle(.plain)
                    .modifier(AgentHeaderControlPointingHandModifier(isEnabled: true))
                } else {
                    usageActionLabel
                }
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

    @ViewBuilder
    private var usageActionLabel: some View {
        if usageKeyHint.isEmpty {
            Text("usage")
                .font(Typography.font(.small, weight: .regular))
                .foregroundStyle(theme.agentTextFg.opacity(0.65))
        } else {
            keyHint(usageKeyHint, action: "usage")
        }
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

/// Popover showing the chat's folder name as heading, secondary selectable and copyable path in a compact bounded width, Scratch isolation explanation, remote status, and Move chat to project action.
struct AgentWorkingFolderPopover: View {
    let folder: AgentWorkingFolder
    let maxWidth: CGFloat
    let onCopyPath: ((String) -> Void)?
    let onMoveToProject: () -> Void

    @Environment(\.themeColors) private var theme
    @Environment(\.motionPaused) private var motionPaused
    @State private var copiedPath: Bool = false
    @State private var copiedResetTask: Task<Void, Never>?
    @State private var isCopyHovered: Bool = false
    @State private var isMoveHovered: Bool = false

    init(
        folder: AgentWorkingFolder,
        maxWidth: CGFloat = ConversationMetrics.workingFolderPopoverWidth,
        onCopyPath: ((String) -> Void)? = nil,
        onMoveToProject: @escaping () -> Void
    ) {
        self.folder = folder
        self.maxWidth = maxWidth
        self.onCopyPath = onCopyPath
        self.onMoveToProject = onMoveToProject
    }

    private var boundedWidth: CGFloat {
        min(ConversationMetrics.workingFolderPopoverWidth, max(Spacing.pixel, maxWidth))
    }

    private var boundedMinWidth: CGFloat {
        min(ConversationMetrics.workingFolderPopoverMinWidth, boundedWidth)
    }

    private var isRemoteAlert: Bool {
        folder.isRemote && folder.remoteStatus != .connected
    }

    private var iconName: String {
        switch (folder.isRemote, folder.kind) {
        case (true, _): "server.rack"
        case (false, .scratch): "doc"
        case (false, .project), (false, .folder): "folder"
        case (false, .unavailable): "exclamationmark.triangle"
        }
    }

    private var accentTint: Color {
        switch (isRemoteAlert, folder.kind) {
        case (true, _):
            folder.remoteStatus == .ended ? theme.roleColor(.textMuted) : theme.roleColor(.warning)
        case (false, .scratch):
            theme.roleColor(.textMuted)
        case (false, .project), (false, .folder):
            theme.roleColor(.focus)
        case (false, .unavailable):
            theme.roleColor(.warning)
        }
    }

    private var hasBodyContent: Bool {
        !folder.path.isEmpty || !folder.detail.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            if hasBodyContent {
                Rectangle()
                    .fill(theme.popupBorder.opacity(HomeMetrics.dialogHeaderDividerOpacity))
                    .frame(height: Spacing.pixel)

                bodySection
            }

            if folder.canMove {
                Rectangle()
                    .fill(theme.popupBorder.opacity(HomeMetrics.dialogFooterDividerOpacity))
                    .frame(height: Spacing.pixel)

                footerSection
            }
        }
        .frame(minWidth: boundedMinWidth, idealWidth: boundedWidth, maxWidth: boundedWidth, alignment: .leading)
        .background(theme.popupBg)
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(folder.popoverHeading)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .center, spacing: Spacing.sm) {
                Image(systemName: iconName)
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(accentTint)
                    .accessibilityHidden(true)

                Text(folder.popoverHeading)
                    .font(Typography.font(.title, weight: .semibold))
                    .foregroundStyle(theme.popupFg)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: Spacing.xs)

                if let kindTag = folder.popoverKindTag {
                    Text(kindTag)
                        .font(Typography.font(.caption, weight: .semibold))
                        .foregroundStyle(accentTint)
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.hairline)
                        .background(
                            accentTint.opacity(HomeMetrics.badgeFillOpacity),
                            in: RoundedRectangle(cornerRadius: Radius.sm)
                        )
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            if let remoteSummary = folder.remoteSummary {
                let disconnected = folder.remoteStatus != .connected
                let statusTint: Color = if disconnected {
                    folder.remoteStatus == .ended ? theme.popupMutedFg : theme.roleColor(.warning)
                } else {
                    theme.roleColor(.done)
                }

                HStack(spacing: Spacing.xs) {
                    Circle()
                        .fill(statusTint)
                        .frame(width: HomeMetrics.statusDotSize, height: HomeMetrics.statusDotSize)
                        .accessibilityHidden(true)
                    Text("Remote · \(remoteSummary)")
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(disconnected && folder.remoteStatus != .ended ? theme.roleColor(.warning) : theme.popupMutedFg)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(Spacing.lg)
    }

    private var bodySection: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            if !folder.path.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    HStack(spacing: Spacing.sm) {
                        Text("Path")
                            .font(Typography.font(.caption, weight: .semibold))
                            .foregroundStyle(theme.popupMutedFg)
                        Spacer(minLength: 0)
                        Button {
                            copyPath(folder.path)
                        } label: {
                            HStack(spacing: Spacing.xs) {
                                Image(systemName: copiedPath ? "checkmark" : "doc.on.doc")
                                    .font(Typography.font(.caption, weight: .semibold))
                                    .accessibilityHidden(true)
                                Text(copiedPath ? "Copied" : "Copy")
                                    .font(Typography.font(.small, weight: .medium))
                            }
                            .foregroundStyle(copiedPath ? theme.roleColor(.done) : theme.popupFg)
                            .padding(.horizontal, Spacing.sm)
                            .frame(height: ConversationMetrics.composerControlHeight)
                            .background(
                                theme.roleColor(.surface).opacity(isCopyHovered || copiedPath ? 1 : 0.75),
                                in: RoundedRectangle(cornerRadius: Radius.md)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.md).strokeBorder(
                                    copiedPath
                                        ? theme.roleColor(.done).opacity(HomeMetrics.attentionRowBorderOpacity)
                                        : theme.popupBorder.opacity(isCopyHovered ? HomeMetrics.borderOpacity : HomeMetrics.subtleBorderOpacity),
                                    lineWidth: Spacing.pixel
                                )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                        }
                        .buttonStyle(.plain)
                        .onHover { isCopyHovered = $0 }
                        .modifier(AgentHeaderControlPointingHandModifier(isEnabled: true))
                        .help("Copy working folder path")
                        .accessibilityLabel(copiedPath ? "Copied path" : "Copy path")
                        .accessibilityValue(folder.path)
                    }

                    Text(folder.path)
                        .font(Typography.font(.small, design: .monospaced))
                        .foregroundStyle(theme.popupSecondaryFg)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("Working folder path")
                        .accessibilityValue(folder.path)
                }
                .padding(Spacing.md)
                .background(
                    theme.roleColor(.surfaceBar),
                    in: RoundedRectangle(cornerRadius: Radius.md)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.md)
                        .strokeBorder(theme.popupBorder.opacity(HomeMetrics.subtleBorderOpacity), lineWidth: Spacing.pixel)
                )
            }

            if !folder.detail.isEmpty {
                Text(folder.detail)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.popupMutedFg)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(Spacing.lg)
    }

    private var footerSection: some View {
        HStack(spacing: 0) {
            Button(action: onMoveToProject) {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: "folder.badge.plus")
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.popupMutedFg)
                        .accessibilityHidden(true)
                    Text("Move chat to project…")
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.popupFg)
                    Spacer(minLength: Spacing.md)
                    Text("SPC m p")
                        .font(Typography.monospacedSmall)
                        .foregroundStyle(theme.popupMutedFg)
                }
                .padding(.horizontal, Spacing.sm)
                .frame(minHeight: EmptyStateMetrics.actionPitch)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    theme.agentTextFg.opacity(isMoveHovered ? HomeMetrics.washOpacity : 0),
                    in: RoundedRectangle(cornerRadius: Radius.md)
                )
                .contentShape(RoundedRectangle(cornerRadius: Radius.md))
            }
            .buttonStyle(.plain)
            .onHover { isMoveHovered = $0 }
            .modifier(AgentHeaderControlPointingHandModifier(isEnabled: true))
            .help("Move chat to project (SPC m p)")
            .accessibilityLabel("Move chat to project")
            .accessibilityHint("Moves this chat into a new or existing project (SPC m p)")
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .background(theme.roleColor(.surfaceBar))
    }

    private func copyPath(_ path: String) {
        if let onCopyPath {
            onCopyPath(path)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }
        copiedResetTask?.cancel()
        copiedPath = true
        if !motionPaused {
            copiedResetTask = Task { @MainActor in
                try? await Task.sleep(for: ConversationMetrics.copiedPathHoldDuration)
                guard !Task.isCancelled else { return }
                copiedPath = false
            }
        }
    }
}

private struct AgentWorkingFolderKeyboardHost: NSViewRepresentable {
    let enabled: Bool
    let popoverOpen: Bool
    let canMove: Bool
    let focusPolicy: (any EditorFocusControlling)?
    let onOpenPopover: @MainActor () -> Void
    let onClosePopover: @MainActor () -> Void
    let onMoveToProject: @MainActor () -> Void
    let onFocusChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> AgentWorkingFolderKeyboardResponder {
        let view = AgentWorkingFolderKeyboardResponder()
        view.configure(
            enabled: enabled,
            popoverOpen: popoverOpen,
            canMove: canMove,
            focusPolicy: focusPolicy,
            onOpenPopover: onOpenPopover,
            onClosePopover: onClosePopover,
            onMoveToProject: onMoveToProject,
            onFocusChange: onFocusChange
        )
        return view
    }

    func updateNSView(_ nsView: AgentWorkingFolderKeyboardResponder, context: Context) {
        nsView.configure(
            enabled: enabled,
            popoverOpen: popoverOpen,
            canMove: canMove,
            focusPolicy: focusPolicy,
            onOpenPopover: onOpenPopover,
            onClosePopover: onClosePopover,
            onMoveToProject: onMoveToProject,
            onFocusChange: onFocusChange
        )
    }

    static func dismantleNSView(_ nsView: AgentWorkingFolderKeyboardResponder, coordinator: ()) {
        nsView.unregisterFromPolicy()
    }
}

@MainActor
package final class AgentWorkingFolderKeyboardResponder: NSView, NativePanelFocusResponder {
    private var enabled = false
    private var popoverOpen = false
    private var canMove = false
    private weak var focusPolicy: (any EditorFocusControlling)?
    private var onOpenPopover: (@MainActor () -> Void)?
    private var onClosePopover: (@MainActor () -> Void)?
    private var onMoveToProject: (@MainActor () -> Void)?
    private var onFocusChange: (@MainActor (Bool) -> Void)?

    override package var acceptsFirstResponder: Bool { enabled }

    package var hasFocusableControls: Bool { enabled }

    func configure(
        enabled: Bool,
        popoverOpen: Bool,
        canMove: Bool,
        focusPolicy: (any EditorFocusControlling)?,
        onOpenPopover: @escaping @MainActor () -> Void,
        onClosePopover: @escaping @MainActor () -> Void,
        onMoveToProject: @escaping @MainActor () -> Void,
        onFocusChange: @escaping @MainActor (Bool) -> Void
    ) {
        if self.focusPolicy !== focusPolicy {
            self.focusPolicy?.unregisterNativePanel(self, kind: .agentWorkingFolder)
        }
        self.enabled = enabled
        self.popoverOpen = popoverOpen
        self.canMove = canMove
        self.focusPolicy = focusPolicy
        self.onOpenPopover = onOpenPopover
        self.onClosePopover = onClosePopover
        self.onMoveToProject = onMoveToProject
        self.onFocusChange = onFocusChange
        if enabled {
            focusPolicy?.registerNativePanel(self, kind: .agentWorkingFolder)
        } else {
            focusPolicy?.unregisterNativePanel(self, kind: .agentWorkingFolder)
            onFocusChange(false)
        }
    }

    func unregisterFromPolicy() {
        focusPolicy?.unregisterNativePanel(self, kind: .agentWorkingFolder)
        onFocusChange?(false)
    }

    package func enterPanelFocus(fromEnd: Bool) {
        onFocusChange?(true)
    }

    package func exitPanelFocus() {
        if popoverOpen {
            popoverOpen = false
            onClosePopover?()
        }
        onFocusChange?(false)
    }

    override package func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, enabled {
            focusPolicy?.registerNativePanel(self, kind: .agentWorkingFolder)
        } else {
            focusPolicy?.unregisterNativePanel(self, kind: .agentWorkingFolder)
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
            if popoverOpen {
                popoverOpen = false
                onClosePopover?()
                return
            }
            focusPolicy?.returnFocusFromNativePanel()
            return
        }
        if event.keyCode == 48, mods.intersection([.command, .control, .option]).isEmpty {
            return
        }
        if enabled,
           [36, 76, 49].contains(event.keyCode),
           mods.intersection([.shift, .command, .control, .option]).isEmpty {
            if popoverOpen {
                if canMove {
                    popoverOpen = false
                    let move = onMoveToProject
                    focusPolicy?.returnFocusFromNativePanel()
                    move?()
                }
            } else {
                popoverOpen = true
                onOpenPopover?()
            }
            return
        }
        super.keyDown(with: event)
    }
}

/// Compact neutral Changes control inside the composer control rail (`:edit_timeline` structured list).
/// Drops smoothly to `4 files` in narrow splits and opens an anchored popover above the button.
public struct AgentSessionChangesControl: View {
    public let state: StructuredListState
    public let onAction: (@MainActor @Sendable (UInt64, String, UInt64) -> Void)?

    @Environment(\.themeColors) private var theme
    @State private var isHovered: Bool = false
    @State private var showPopover: Bool = false

    public init(
        state: StructuredListState,
        onAction: (@MainActor @Sendable (UInt64, String, UInt64) -> Void)?
    ) {
        self.state = state
        self.onAction = onAction
    }

    private var fullLabel: String {
        if !state.list.statusLabel.isEmpty { return state.list.statusLabel }
        if !state.list.subtitle.isEmpty { return state.list.subtitle }
        let count = state.rows.count
        return count == 1 ? "1 file" : "\(count) files"
    }

    private var compactLabel: String {
        if !state.list.subtitle.isEmpty { return state.list.subtitle }
        let count = state.rows.count
        return count == 1 ? "1 file" : "\(count) files"
    }

    private var fullAttributedLabel: AttributedString {
        var result = AttributedString(fullLabel)
        result.font = Typography.font(.body, weight: .medium)
        result.foregroundColor = theme.agentSecondaryFg
        if let range = result.range(of: " · ") {
            let suffix = range.lowerBound..<result.endIndex
            result[suffix].font = Typography.font(.body)
            result[suffix].foregroundColor = theme.agentMutedFg
        }
        return result
    }

    public var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: Spacing.sm) {
                Image(systemName: "plus.forwardslash.minus")
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(theme.agentMutedFg)
                    .accessibilityHidden(true)

                ViewThatFits(in: .horizontal) {
                    Text(fullAttributedLabel)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(compactLabel)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.agentSecondaryFg)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Image(systemName: showPopover ? "chevron.down" : "chevron.up")
                    .font(Typography.font(.micro, weight: .semibold))
                    .foregroundStyle(theme.agentMutedFg)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, ConversationMetrics.composerPillPaddingH)
            .frame(height: ConversationMetrics.composerControlHeight)
            .background {
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(theme.agentTextFg.opacity(isHovered || showPopover ? HomeMetrics.washOpacity : 0))
            }
            .overlay {
                RoundedRectangle(cornerRadius: Radius.md)
                    .strokeBorder(
                        theme.roleColor(.border).opacity(HomeMetrics.neutralButtonBorderOpacity),
                        lineWidth: Spacing.pixel
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .disabled(onAction == nil)
        .onHover { isHovered = $0 }
        .onChange(of: state.list.offer) { _, next in
            if next == 0 { showPopover = false }
        }
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            AgentSessionChangesPopover(
                state: state,
                onSelectRow: { offer, rowID in
                    guard state.list.offer == offer else { return }
                    showPopover = false
                    onAction?(offer, "review_file", rowID)
                },
                onBrowseAll: { offer in
                    guard state.list.offer == offer else { return }
                    showPopover = false
                    onAction?(offer, "browse_files", 0)
                }
            )
            .environment(\.themeColors, theme)
            .onExitCommand { showPopover = false }
        }
        .help("Session file changes (] F to search all)")
        .accessibilityLabel("Session changes")
        .accessibilityValue(fullLabel)
        .accessibilityHint("Shows files changed in this session; opens Review for pending files or opens settled files directly")
        .accessibilityAddTraits(.isButton)
        .modifier(AgentHeaderControlPointingHandModifier(isEnabled: onAction != nil))
        .anatomyPart("conversation.changes", text: fullLabel, font: .body)
    }
}

/// Anchored Changes popover matching `AgentWorkingFolderPopover` surface grammar, with inline filter,
/// Xcode-style path-then-file breadcrumbs, honest status capsules, and an `All files ] F` footer.
struct AgentSessionChangesPopover: View {
    let state: StructuredListState
    let onSelectRow: (UInt64, UInt64) -> Void
    let onBrowseAll: (UInt64) -> Void

    @Environment(\.themeColors) private var theme
    @State private var filterText: String = ""
    @State private var hoveredRowID: UInt64?

    private var filteredRows: [Wire.StructuredListRow] {
        let rows = Array(state.rows)
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        let lowered = query.localizedLowercase
        return rows.filter { row in
            row.title.localizedLowercase.contains(lowered)
                || row.badge.localizedLowercase.contains(lowered)
                || row.subtitle.localizedLowercase.contains(lowered)
        }
    }

    var body: some View {
        let capturedOffer = state.list.offer

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Spacing.md) {
                HStack(spacing: Spacing.sm) {
                    Text(state.list.title.isEmpty ? "Changes" : state.list.title)
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .foregroundStyle(theme.popupFg)
                    Spacer(minLength: Spacing.sm)
                    if !state.list.statusLabel.isEmpty {
                        Text(state.list.statusLabel)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.popupMutedFg)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: Spacing.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.popupMutedFg)
                        .accessibilityHidden(true)
                    TextField("Filter files…", text: $filterText)
                        .textFieldStyle(.plain)
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.popupFg)
                    if !filterText.isEmpty {
                        Button {
                            filterText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.popupMutedFg)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear filter")
                    }
                }
                .padding(.horizontal, Spacing.md)
                .frame(height: ConversationMetrics.changesFilterHeight)
                .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: Radius.md))
                .overlay {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .strokeBorder(theme.popupBorder.opacity(HomeMetrics.borderOpacity), lineWidth: Spacing.pixel)
                }
            }
            .padding(Spacing.lg)

            Rectangle()
                .fill(theme.popupBorder.opacity(HomeMetrics.dialogHeaderDividerOpacity))
                .frame(height: Spacing.pixel)

            if filteredRows.isEmpty {
                Text("No matching files")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.popupMutedFg)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, Spacing.xl)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: Spacing.hairline) {
                        ForEach(filteredRows, id: \.id) { row in
                            changeRow(row, offer: capturedOffer)
                        }
                    }
                    .padding(Spacing.sm)
                }
                .frame(maxHeight: ConversationMetrics.changesPopoverMaxHeight)
            }

            Rectangle()
                .fill(theme.popupBorder.opacity(HomeMetrics.dialogFooterDividerOpacity))
                .frame(height: Spacing.pixel)

            HStack(spacing: Spacing.sm) {
                Button {
                    onBrowseAll(capturedOffer)
                } label: {
                    HStack(spacing: Spacing.sm) {
                        Image(systemName: "magnifyingglass")
                            .font(Typography.font(.small))
                            .accessibilityHidden(true)
                        Text("All files")
                            .font(Typography.font(.body, weight: .medium))
                        Spacer(minLength: Spacing.md)
                        Text("] F")
                            .font(Typography.monospacedSmall)
                            .foregroundStyle(theme.popupMutedFg)
                    }
                    .foregroundStyle(theme.popupFg)
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, Spacing.xs)
                    .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Search all Agent changed files")
                .accessibilityHint("] F")
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.sm)
            .background(theme.roleColor(.surfaceBar))
        }
        .frame(width: ConversationMetrics.changesPopoverWidth, alignment: .leading)
        .background(theme.popupBg)
        .clipShape(RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius)
                .strokeBorder(theme.popupBorder, lineWidth: Spacing.pixel)
        )
    }

    private func changeRow(_ row: Wire.StructuredListRow, offer: UInt64) -> some View {
        let isCurrent = state.list.currentID != 0 && row.id == state.list.currentID
        let isHovered = hoveredRowID == row.id
        let rowFill: Color = if isCurrent {
            theme.roleColor(.focus).opacity(HomeMetrics.focusRowFillOpacity)
        } else if isHovered {
            theme.agentTextFg.opacity(HomeMetrics.washOpacity)
        } else {
            .clear
        }

        return Button {
            onSelectRow(offer, row.id)
        } label: {
            HStack(spacing: Spacing.sm) {
                XcodePathBreadcrumbView(path: row.title, emphasized: true, fontStep: .body)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: Spacing.sm) {
                    if !row.meta.isEmpty {
                        Text(row.meta)
                            .font(Typography.monospacedSmall)
                            .foregroundStyle(theme.popupMutedFg)
                            .lineLimit(1)
                    }
                    if !row.subtitle.isEmpty {
                        statusCapsule(text: row.subtitle, tone: row.tone)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowFill, in: RoundedRectangle(cornerRadius: Radius.sm))
            .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredRowID = hovering ? row.id : (hoveredRowID == row.id ? nil : hoveredRowID)
        }
        .help(row.badge.isEmpty ? row.title : row.badge)
        .accessibilityLabel(rowAccessibilityLabel(row))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func statusCapsule(text: String, tone: Wire.StructuredListTone) -> some View {
        let tint: Color = switch tone {
        case .accent: theme.roleColor(.focus)
        case .success: theme.roleColor(.done)
        case .error: theme.roleColor(.failure)
        case .warning: theme.roleColor(.warning)
        default: theme.roleColor(.textMuted)
        }
        return Text(text)
            .font(Typography.font(.caption, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.hairline)
            .background(tint.opacity(ConversationMetrics.changesStatusPillOpacity), in: Capsule())
    }

    private func rowAccessibilityLabel(_ row: Wire.StructuredListRow) -> String {
        let fullPath = row.badge.isEmpty ? row.title : row.badge
        let verb = row.tone == .accent ? "Review" : "Open"
        let status = row.subtitle.isEmpty ? "" : ", \(row.subtitle)"
        return "\(verb) \(fullPath)\(status)"
    }
}

private struct AgentModelPillKeyboardHost: NSViewRepresentable {
    let enabled: Bool
    let popoverOpen: Bool
    let focusPolicy: (any EditorFocusControlling)?
    let onTogglePopover: @MainActor () -> Void
    let onClosePopover: @MainActor () -> Void
    let onPickModel: @MainActor () -> Void
    let onFocusChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> AgentModelPillKeyboardResponder {
        let view = AgentModelPillKeyboardResponder()
        view.configure(
            enabled: enabled,
            popoverOpen: popoverOpen,
            focusPolicy: focusPolicy,
            onTogglePopover: onTogglePopover,
            onClosePopover: onClosePopover,
            onPickModel: onPickModel,
            onFocusChange: onFocusChange
        )
        return view
    }

    func updateNSView(_ nsView: AgentModelPillKeyboardResponder, context: Context) {
        nsView.configure(
            enabled: enabled,
            popoverOpen: popoverOpen,
            focusPolicy: focusPolicy,
            onTogglePopover: onTogglePopover,
            onClosePopover: onClosePopover,
            onPickModel: onPickModel,
            onFocusChange: onFocusChange
        )
    }

    static func dismantleNSView(_ nsView: AgentModelPillKeyboardResponder, coordinator: ()) {
        nsView.unregisterFromPolicy()
    }
}

@MainActor
private final class AgentModelPillKeyboardResponder: NSView, NativePanelFocusResponder {
    private var enabled = false
    private var popoverOpen = false
    private weak var focusPolicy: (any EditorFocusControlling)?
    private var onTogglePopover: (@MainActor () -> Void)?
    private var onClosePopover: (@MainActor () -> Void)?
    private var onPickModel: (@MainActor () -> Void)?
    private var onFocusChange: (@MainActor (Bool) -> Void)?

    override var acceptsFirstResponder: Bool { enabled }

    var hasFocusableControls: Bool { enabled }

    func configure(
        enabled: Bool,
        popoverOpen: Bool,
        focusPolicy: (any EditorFocusControlling)?,
        onTogglePopover: @escaping @MainActor () -> Void,
        onClosePopover: @escaping @MainActor () -> Void,
        onPickModel: @escaping @MainActor () -> Void,
        onFocusChange: @escaping @MainActor (Bool) -> Void
    ) {
        if self.focusPolicy !== focusPolicy {
            self.focusPolicy?.unregisterNativePanel(self, kind: .agentModelPill)
        }
        self.enabled = enabled
        self.popoverOpen = popoverOpen
        self.focusPolicy = focusPolicy
        self.onTogglePopover = onTogglePopover
        self.onClosePopover = onClosePopover
        self.onPickModel = onPickModel
        self.onFocusChange = onFocusChange
        if enabled {
            focusPolicy?.registerNativePanel(self, kind: .agentModelPill)
        } else {
            focusPolicy?.unregisterNativePanel(self, kind: .agentModelPill)
            onFocusChange(false)
        }
    }

    func unregisterFromPolicy() {
        focusPolicy?.unregisterNativePanel(self, kind: .agentModelPill)
        onFocusChange?(false)
    }

    func enterPanelFocus(fromEnd: Bool) {
        onFocusChange?(true)
    }

    func exitPanelFocus() {
        if popoverOpen {
            popoverOpen = false
            onClosePopover?()
        }
        onFocusChange?(false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, enabled {
            focusPolicy?.registerNativePanel(self, kind: .agentModelPill)
        } else {
            focusPolicy?.unregisterNativePanel(self, kind: .agentModelPill)
            onFocusChange?(false)
        }
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if event.keyCode == 97, mods.intersection([.command, .control, .option]).isEmpty {
            _ = focusPolicy?.cycleNativePanelFocus(reverse: mods.contains(.shift))
            return
        }
        if event.keyCode == 53, mods.isEmpty {
            if popoverOpen {
                popoverOpen = false
                onClosePopover?()
                return
            }
            focusPolicy?.returnFocusFromNativePanel()
            return
        }
        if enabled,
           [40, 34, 49].contains(event.keyCode),
           mods.intersection([.command, .control, .option]).isEmpty {
            onTogglePopover?()
            return
        }
        if enabled,
           [36, 76].contains(event.keyCode),
           mods.intersection([.shift, .command, .control, .option]).isEmpty {
            popoverOpen = false
            let pick = onPickModel
            focusPolicy?.returnFocusFromNativePanel()
            pick?()
            return
        }
        super.keyDown(with: event)
    }
}
