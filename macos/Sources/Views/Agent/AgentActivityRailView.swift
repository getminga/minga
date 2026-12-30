import MingaProtocol
import SwiftUI

/// Groups consecutive non-prose `Thought` and `Tool` steps into one quiet, borderless disclosure
/// line that stays collapsed while working and opens cleanly under a subtle left rule on demand
/// or when a step fails, is stopped, or offers folder recovery.
struct AgentActivityRailView: View {
    let entries: [ChatMessageEntry]
    let state: AgentChatState
    let isActivePhase: Bool
    let followedByProse: Bool
    var canStop = false
    var isFocused = false
    let sendAction: ViewActionHandler<AgentToolCallCard.Action>?

    @Environment(\.themeColors) private var theme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.motionPaused) private var motionPaused

    private var reduceMotion: Bool { systemReduceMotion || motionPaused }

    private var toolEntries: [ChatMessageEntry] {
        entries.filter {
            switch $0 {
            case .toolCall, .styledToolCall: return true
            default: return false
            }
        }
    }

    private var hasFailure: Bool {
        toolEntries.contains { Self.spineState(of: $0) == .failed }
    }

    private var hasStopped: Bool {
        toolEntries.contains { Self.spineState(of: $0) == .stopped }
    }

    private var liveThinkingEntry: ChatMessageEntry? {
        guard isActivePhase, case .thinking(_, _, let collapsed, let durationMs) = entries.last, !collapsed, durationMs == 0 else {
            return nil
        }
        return entries.last
    }

    private var runningToolEntry: ChatMessageEntry? {
        toolEntries.last { Self.spineState(of: $0) == .working }
    }

    private var isWorking: Bool {
        entries.isEmpty || isActivePhase || runningToolEntry != nil || liveThinkingEntry != nil
    }

    private var defaultFolded: Bool {
        if entries.isEmpty { return true }
        return !Self.keepsOpenWhenFinished(entries)
    }

    private var choices: AgentChatState.RailChoices {
        guard let firstMessageID = entries.first?.id else { return .init() }
        return state.railChoices(firstMessageID: firstMessageID)
    }

    static func resolveFoldState(
        entries: [ChatMessageEntry],
        choices: AgentChatState.RailChoices
    ) -> (folded: Bool, unacknowledgedAttentionID: Int?) {
        if entries.isEmpty { return (true, nil) }
        let attentionID = unacknowledgedAttentionID(in: entries, acknowledged: choices.acknowledgedAttentionIDs)
        if attentionID != nil {
            return (false, attentionID)
        }
        return (choices.foldOverride ?? !keepsOpenWhenFinished(entries), nil)
    }

    static func attentionEntryIDs(in entries: some Sequence<ChatMessageEntry>) -> [Int] {
        entries.compactMap { entry in
            let state = spineState(of: entry)
            if state == .failed || state == .stopped || toolStep(of: entry)?.folderRecovery != nil {
                return entry.id
            }
            return nil
        }
    }

    static func unacknowledgedAttentionID(
        in entries: some Sequence<ChatMessageEntry>,
        acknowledged: Set<Int>
    ) -> Int? {
        attentionEntryIDs(in: entries).last { !acknowledged.contains($0) }
    }

    static func scrollTarget(
        entries: [ChatMessageEntry],
        isWorking: Bool,
        liveThinkingID: Int?,
        unacknowledgedAttentionID: Int?
    ) -> (id: String, anchor: UnitPoint)? {
        if let attentionID = unacknowledgedAttentionID {
            return ("entry-\(attentionID)", .center)
        }
        guard isWorking else { return nil }
        if let liveThinkingID {
            return ("entry-\(liveThinkingID)", .bottom)
        }
        if let last = entries.last {
            return ("entry-\(last.id)", .bottom)
        }
        return nil
    }

    var body: some View {
        let choices = choices
        let foldState = Self.resolveFoldState(entries: entries, choices: choices)
        let folded = foldState.folded
        let info = AgentActivityRailSummary.compute(
            entries: entries,
            toolEntries: toolEntries,
            isWorking: isWorking,
            liveThinking: liveThinkingEntry != nil,
            runningTool: runningToolEntry,
            hasFailure: hasFailure,
            hasStopped: hasStopped,
            folded: folded
        )
        let railShape = RoundedRectangle(cornerRadius: Radius.md)
        VStack(alignment: .leading, spacing: 0) {
            headerBar(info: info, folded: folded)

            if !folded && !entries.isEmpty {
                expandedBody(unacknowledgedAttentionID: foldState.unacknowledgedAttentionID)
            }
        }
        .padding(.horizontal, isFocused ? Spacing.md + Spacing.hairline : 0)
        .padding(.vertical, isFocused ? Spacing.sm : 0)
        .background {
            if isFocused {
                railShape
                    .fill(theme.roleColor(.focus).opacity(ConversationMetrics.focusRailWashOpacity))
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
        .clipShape(isFocused ? AnyShape(railShape) : AnyShape(Rectangle()))
    }

    // MARK: - Header

    private func headerBar(
        info: AgentActivityRailSummary.Header,
        folded: Bool
    ) -> some View {
        HStack(spacing: Spacing.sm) {
            Button {
                guard let firstMessageID = entries.first?.id else { return }
                let attentionIDs = Self.attentionEntryIDs(in: entries)
                state.setRailFolded(
                    !folded,
                    firstMessageID: firstMessageID,
                    isWorking: isWorking,
                    acknowledgedAttentionIDs: attentionIDs
                )
            } label: {
                let isQuietFoldedDone = folded && info.state == .done
                HStack(spacing: isQuietFoldedDone ? Spacing.sm : ConversationMetrics.stepMarkGap) {
                    headerMark(state: info.state)
                    if let commandParts = info.commandParts {
                        let baseStep: Typography.Step = isQuietFoldedDone ? .small : .body
                        let verbWeight: Font.Weight = isFocused ? .medium : (info.state == .done ? .regular : .medium)
                        let verbColor = isFocused ? theme.agentTextFg : (isQuietFoldedDone ? theme.agentTextFg.opacity(0.50) : headerTitleColor(state: info.state))
                        AgentInlineCodeCommandText(
                            parts: commandParts,
                            verbFont: Typography.font(baseStep, weight: verbWeight),
                            verbColor: verbColor,
                            codeFont: Typography.relative(to: baseStep.rawValue, scale: ConversationMetrics.inlineCodeScale, design: .monospaced),
                            theme: theme,
                            truncationMode: .middle
                        )
                        .contentTransition(.identity)
                        .transaction { $0.animation = nil }
                    } else {
                        Text(info.title)
                            .font(Typography.font(isQuietFoldedDone ? .small : .body, weight: isFocused ? .medium : (info.state == .done ? .regular : .medium)))
                            .foregroundStyle(isFocused ? theme.agentTextFg : (isQuietFoldedDone ? theme.agentTextFg.opacity(0.50) : headerTitleColor(state: info.state)))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .contentTransition(.identity)
                            .transaction { $0.animation = nil }
                    }
                    if folded && !isWorking && !info.trailing.isEmpty {
                        Text("·")
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.agentTextFg.opacity(isFocused ? 0.45 : 0.30))
                            .accessibilityHidden(true)
                        Text(info.trailing)
                            .font(Typography.font(.small, design: .monospaced).monospacedDigit())
                            .foregroundStyle(theme.agentTextFg.opacity(isFocused ? 0.65 : 0.42))
                            .fixedSize()
                            .contentTransition(.identity)
                            .transaction { $0.animation = nil }
                    }
                    if !entries.isEmpty {
                        Image(systemName: folded ? "chevron.right" : "chevron.down")
                            .font(Typography.font(.caption, weight: .medium))
                            .foregroundStyle(info.state == .working ? theme.roleColor(.minga) : theme.agentTextFg.opacity(isFocused ? 0.60 : 0.40))
                            .fixedSize()
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(entries.isEmpty)
            .pointingHandCursor(isEnabled: !entries.isEmpty)
            .accessibilityLabel(info.title)
            .accessibilityHint(entries.isEmpty ? "" : (folded ? "Expands activity steps" : "Folds activity steps"))

            if isFocused && !entries.isEmpty {
                HStack(spacing: Spacing.xs) {
                    Text("↵ / za")
                        .font(Typography.font(.caption, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.agentSecondaryFg)
                    Text(folded ? "expand" : "fold")
                        .font(Typography.font(.caption))
                        .foregroundStyle(theme.agentMutedFg)
                }
                .fixedSize()
                .accessibilityHidden(true)
            } else if folded, info.state == .working, liveThinkingEntry == nil, let runningToolEntry,
               let step = Self.toolStep(of: runningToolEntry),
               step.startedAtUnixMs != nil || (canStop && step.stopKey != nil) {
                AgentToolRunningMetadata(
                    startedAtUnixMs: step.startedAtUnixMs,
                    stopKey: canStop ? step.stopKey : nil,
                    insideRail: true
                )
                .transaction { $0.animation = nil }
            } else if (isWorking || !folded) && !info.trailing.isEmpty {
                Text(info.trailing)
                    .font(Typography.font(.small, design: .monospaced).monospacedDigit())
                    .foregroundStyle(theme.agentMutedFg)
                    .fixedSize()
                    .contentTransition(.identity)
                    .transaction { $0.animation = nil }
            }
        }
        .padding(.vertical, isFocused ? 0 : ConversationMetrics.railHeaderPaddingV)
    }

    private func headerMark(state: SpineState) -> some View {
        Group {
            if state == .done {
                Image(systemName: "checkmark")
                    .font(Typography.font(.caption, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.done).opacity(isFocused ? 0.90 : 0.60))
                    .accessibilityLabel(state.accessibilityLabel)
            } else {
                StateMark(state: state)
                    .frame(width: AgentToolCallCard.markSize, height: AgentToolCallCard.markSize)
            }
        }
        .frame(width: ConversationMetrics.stepMarkColumnWidth, height: ConversationMetrics.stepMarkColumnWidth)
        .transaction { $0.animation = nil }
    }

    private func headerTitleColor(state: SpineState) -> Color {
        switch state {
        case .working: return theme.roleColor(.minga)
        case .failed: return theme.roleColor(.failure)
        case .done, .stopped, .needsYou, .waiting: return theme.agentSecondaryFg
        }
    }

    private var ruleColor: Color {
        if hasFailure { return theme.roleColor(.failure).opacity(0.32) }
        if isWorking { return theme.roleColor(.minga).opacity(0.35) }
        return theme.agentTextFg.opacity(0.14)
    }

    // MARK: - Body

    private func expandedBody(unacknowledgedAttentionID: Int?) -> some View {
        let target = Self.scrollTarget(
            entries: entries,
            isWorking: isWorking,
            liveThinkingID: liveThinkingEntry?.id,
            unacknowledgedAttentionID: unacknowledgedAttentionID
        )

        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    ForEach(entries) { entry in
                        let isLive = liveThinkingEntry?.id == entry.id
                        railEntryView(entry, liveThinking: isLive)
                            .id("entry-\(entry.id)")
                            .transition(rowTransition)
                    }
                }
                .padding(.top, ConversationMetrics.railBodyPaddingTop)
                .padding(.bottom, ConversationMetrics.railBodyPaddingBottom)
                .padding(.leading, ConversationMetrics.outerInset + Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modernOverlayScrollbars()
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: ConversationMetrics.railMaxHeight)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(ruleColor)
                    .frame(width: ConversationMetrics.railRuleWidth)
                    .padding(.vertical, Spacing.xs)
                    .padding(.leading, ConversationMetrics.thinkingRuleLeadingOffset)
            }
            .onChange(of: target?.id, initial: true) { previous, id in
                guard let id, let target else { return }
                // Snap nested rail scrolling during active bursts so overlapping NSClipView animations never stack inside the outer transcript scroll view.
                let scrollAnimation: Animation? = (!isWorking && !reduceMotion && previous != id)
                    ? .easeOut(duration: 0.12)
                    : nil
                if let scrollAnimation {
                    withAnimation(scrollAnimation) {
                        proxy.scrollTo(id, anchor: target.anchor)
                    }
                } else {
                    proxy.scrollTo(id, anchor: target.anchor)
                }
            }
        }
    }

    private var rowTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        return .opacity.combined(with: .offset(y: Spacing.sm))
    }

    @ViewBuilder
    private func railEntryView(_ entry: ChatMessageEntry, liveThinking: Bool) -> some View {
        switch entry {
        case .thinking(_, let text, _, let durationMs):
            inlineThinkingRow(text: text, durationMs: durationMs, live: liveThinking)
        case .toolCall(let id, let name, let summary, let status, let isError, let collapsed, let autoApprovedScope, let durationMs, let result, _, let previewLines, let offer, let sourceOffer, let step):
            AgentToolCallCard(
                messageID: id, name: name, summary: summary, status: status, isError: isError, step: step,
                collapsed: collapsed, autoApprovedScope: autoApprovedScope,
                result: result, resultLines: nil, previewLines: previewLines,
                retainedOutputOffer: offer, sourceOffer: sourceOffer,
                durationMs: durationMs, insideRail: true, canStop: canStop, sendAction: sendAction
            )
        case .styledToolCall(let id, let name, let summary, let status, let isError, let collapsed, let autoApprovedScope, let durationMs, let resultLines, _, let previewLines, let offer, let sourceOffer, let step):
            AgentToolCallCard(
                messageID: id, name: name, summary: summary, status: status, isError: isError, step: step,
                collapsed: collapsed, autoApprovedScope: autoApprovedScope,
                result: nil, resultLines: resultLines, previewLines: previewLines,
                retainedOutputOffer: offer, sourceOffer: sourceOffer,
                durationMs: durationMs, insideRail: true, canStop: canStop, sendAction: sendAction
            )
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func inlineThinkingRow(text: String, durationMs: UInt32, live: Bool) -> some View {
        if live {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(spacing: ConversationMetrics.stepMarkGap) {
                    StateMark(state: .working)
                        .frame(width: AgentToolCallCard.markSize, height: AgentToolCallCard.markSize)
                        .frame(width: ConversationMetrics.stepMarkColumnWidth, height: ConversationMetrics.stepMarkColumnWidth)
                    Text("Thinking…")
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.roleColor(.minga))
                    Spacer(minLength: 0)
                }
                .frame(minHeight: ConversationMetrics.railRowMinHeight)

                if !text.isEmpty {
                    Text(AgentConversationList.lastLines(of: text, count: AgentConversationList.liveThinkingLines))
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .textSelection(.enabled)
                        .lineSpacing(ConversationMetrics.monoOutputLineSpacing)
                        .lineLimit(AgentConversationList.liveThinkingLines)
                        .truncationMode(.head)
                        .padding(.vertical, Spacing.hairline)
                        .padding(.leading, ConversationMetrics.outerInset)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(theme.roleColor(.minga).opacity(0.65))
                                .frame(width: ConversationMetrics.thinkingRuleWidth)
                        }
                        .padding(.leading, ConversationMetrics.thinkingRuleLeadingOffset)
                        .padding(.bottom, Spacing.xs)
                }
            }
        } else {
            let label = AgentChatView.foldedThoughtLabel(durationMs: durationMs)
            HStack(alignment: .firstTextBaseline, spacing: ConversationMetrics.stepMarkGap) {
                Image(systemName: "brain")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.agentMutedFg)
                    .frame(width: ConversationMetrics.stepMarkColumnWidth, height: ConversationMetrics.stepMarkColumnWidth)
                inlineThoughtText(text, durationMs: durationMs)
                    .lineSpacing(Spacing.hairline)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, Spacing.hairline)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(text.isEmpty ? label : "\(label): \(text)")
        }
    }

    private func inlineThoughtText(_ text: String, durationMs: UInt32) -> Text {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = AgentChatView.foldedThoughtLabel(durationMs: durationMs)
        var result = AttributedString(trimmed.isEmpty ? label : "\(label): ")
        result.font = Typography.font(.body, weight: .medium)
        result.foregroundColor = theme.agentSecondaryFg

        if !trimmed.isEmpty {
            var body = AttributedString(trimmed)
            body.font = Typography.font(.body)
            body.foregroundColor = theme.agentMutedFg
            result += body
        }
        return Text(result)
    }

    static func keepsOpenWhenFinished(_ entries: some Sequence<ChatMessageEntry>) -> Bool {
        entries.contains { entry in
            let state = spineState(of: entry)
            if state == .failed || state == .stopped { return true }
            return toolStep(of: entry)?.folderRecovery != nil
        }
    }

    private static func toolStep(of entry: ChatMessageEntry) -> Wire.ToolStep? {
        switch entry {
        case .toolCall(_, _, _, _, _, _, _, _, _, _, _, _, _, let step),
             .styledToolCall(_, _, _, _, _, _, _, _, _, _, _, _, _, let step):
            return step
        default:
            return nil
        }
    }

    static func spineState(of entry: ChatMessageEntry) -> SpineState {
        switch entry {
        case .toolCall(_, _, _, let status, let isError, _, _, _, _, _, _, _, _, let step),
             .styledToolCall(_, _, _, let status, let isError, _, _, _, _, _, _, _, _, let step):
            return AgentToolCallCard.resolvedState(step: step, status: status, isError: isError)
        default:
            return .done
        }
    }
}

/// Computes dynamic live and completed summary headers for an `AgentActivityRailView`.
enum AgentActivityRailSummary {
    struct Header: Equatable {
        let title: String
        let trailing: String
        let state: SpineState
        let commandParts: AgentToolCallCard.ToolSentenceParts?

        init(title: String, trailing: String, state: SpineState, commandParts: AgentToolCallCard.ToolSentenceParts? = nil) {
            self.title = title
            self.trailing = trailing
            self.state = state
            self.commandParts = commandParts
        }
    }

    static func compute(
        entries: [ChatMessageEntry],
        toolEntries: [ChatMessageEntry],
        isWorking: Bool,
        liveThinking: Bool,
        runningTool: ChatMessageEntry?,
        hasFailure: Bool,
        hasStopped: Bool,
        folded: Bool = true
    ) -> Header {
        if entries.isEmpty {
            return Header(title: "\(SpineState.working.word)…", trailing: "", state: .working)
        }

        if isWorking {
            let stepCount = toolEntries.count
            let countLabel = stepCount > 0 ? "\(stepCount) \(stepCount == 1 ? "step" : "steps")" : ""
            if !folded {
                let title = stepCount > 0
                    ? "\(SpineState.working.word) · \(countLabel)"
                    : "\(SpineState.working.word)…"
                return Header(title: title, trailing: "", state: .working)
            }
            if liveThinking {
                return Header(title: "Thinking…", trailing: countLabel, state: .working)
            }
            if let runningTool {
                let (sentence, commandParts) = activePhrase(for: runningTool)
                return Header(title: sentence, trailing: countLabel, state: .working, commandParts: commandParts)
            }
            return Header(title: "\(SpineState.working.word)…", trailing: countLabel, state: .working)
        }

        let thinkingDurationMs = totalThinkingDurationMs(in: entries)
        if toolEntries.isEmpty {
            return Header(title: AgentChatView.foldedThoughtLabel(durationMs: thinkingDurationMs), trailing: "", state: .done)
        }

        var reads = 0
        var edits = 0
        var searches = 0
        var commands = 0
        var failures = 0
        var stopped = 0
        var totalDurationMs: UInt64 = UInt64(thinkingDurationMs)

        for entry in toolEntries {
            let state = AgentActivityRailView.spineState(of: entry)
            let (name, sentence, durationMs) = toolMetadata(entry)
            totalDurationMs += UInt64(durationMs)

            switch state {
            case .failed:
                failures += 1
            case .stopped:
                stopped += 1
            case .done, .working, .needsYou, .waiting:
                switch category(name: name, sentence: sentence) {
                case .read(let count): reads += count
                case .edit(let count): edits += count
                case .search(let count): searches += count
                case .command(let count): commands += count
                }
            }
        }

        var parts: [String] = []
        if thinkingDurationMs > 0 {
            parts.append(AgentChatView.foldedThoughtLabel(durationMs: thinkingDurationMs))
        }
        if reads > 0 {
            parts.append(phrase(first: parts.isEmpty, cap: "Read", low: "read", count: reads, singular: "file", plural: "files"))
        }
        if edits > 0 {
            parts.append(phrase(first: parts.isEmpty, cap: "Edited", low: "edited", count: edits, singular: "file", plural: "files"))
        }
        if searches > 0 {
            parts.append(phrase(first: parts.isEmpty, cap: "Searched", low: "searched", count: searches, singular: "time", plural: "times"))
        }
        if commands > 0 {
            parts.append(phrase(first: parts.isEmpty, cap: "Ran", low: "ran", count: commands, singular: "command", plural: "commands"))
        }
        if failures > 0 {
            let word = SpineState.failed.word
            let lower = word.lowercased()
            let unit = failures == 1 ? "step" : "steps"
            parts.append(parts.isEmpty ? "\(word) \(failures) \(unit)" : "\(failures) \(lower)")
        }
        if stopped > 0 {
            let word = SpineState.stopped.word
            let lower = word.lowercased()
            let unit = stopped == 1 ? "step" : "steps"
            parts.append(parts.isEmpty ? "\(word) \(stopped) \(unit)" : "\(stopped) \(lower)")
        }

        let title = parts.isEmpty ? "Ran \(toolEntries.count) \(toolEntries.count == 1 ? "step" : "steps")" : parts.joined(separator: ", ")
        let clampedMs = UInt32(min(totalDurationMs, UInt64(UInt32.max)))
        let trailing = AgentToolCallCard.durationLabel(clampedMs) ?? ""
        let state: SpineState = hasFailure ? .failed : (hasStopped ? .stopped : .done)
        return Header(title: title, trailing: trailing, state: state)
    }

    private enum Category {
        case read(Int)
        case edit(Int)
        case search(Int)
        case command(Int)
    }

    private static func totalThinkingDurationMs(in entries: [ChatMessageEntry]) -> UInt32 {
        var total: UInt64 = 0
        for entry in entries {
            if case .thinking(_, _, _, let durationMs) = entry {
                total += UInt64(durationMs)
            }
        }
        return UInt32(min(total, UInt64(UInt32.max)))
    }

    private static func phrase(first: Bool, cap: String, low: String, count: Int, singular: String, plural: String) -> String {
        "\(first ? cap : low) \(count) \(count == 1 ? singular : plural)"
    }

    private static func activePhrase(for entry: ChatMessageEntry) -> (title: String, commandParts: AgentToolCallCard.ToolSentenceParts?) {
        let (name, sentence, _) = toolMetadata(entry)
        let raw = sentence.isEmpty ? name : sentence
        let parts = AgentToolCallCard.splitSentenceParts(raw, toolName: name)
        let combined = parts.target.isEmpty ? parts.verb : "\(parts.verb) \(parts.target)\(parts.suffix)"
        let title = combined.hasSuffix("…") ? combined : "\(combined)…"
        guard parts.isCommand && !parts.target.isEmpty else {
            return (title, nil)
        }
        let suffix: String
        if !parts.suffix.isEmpty {
            suffix = parts.suffix.hasSuffix("…") ? parts.suffix : "\(parts.suffix)…"
        } else {
            suffix = parts.target.hasSuffix("…") ? "" : "…"
        }
        let commandParts = AgentToolCallCard.ToolSentenceParts(
            verb: parts.verb,
            target: parts.target,
            suffix: suffix,
            isCommand: true
        )
        return (title, commandParts)
    }

    private static func toolMetadata(_ entry: ChatMessageEntry) -> (name: String, sentence: String, durationMs: UInt32) {
        switch entry {
        case .toolCall(_, let name, let summary, _, _, _, _, let durationMs, _, _, _, _, _, let step),
             .styledToolCall(_, let name, let summary, _, _, _, _, let durationMs, _, _, _, _, _, let step):
            let text = step.text.isEmpty ? (summary.isEmpty ? name : "\(name) \(summary)") : step.text
            return (name, text, durationMs)
        default:
            return ("", "", 0)
        }
    }

    private static func category(name: String, sentence: String) -> Category {
        let lower = name.lowercased()
        switch lower {
        case "read_file", "read", "list_directory":
            return .read(1)
        case "edit_file", "edit", "multi_edit_file", "apply_diff", "write_file", "delete_file":
            return .edit(1)
        case "grep", "find":
            return .search(1)
        case "minga_tool_group", "tool_group":
            if sentence.hasPrefix("Searched") || sentence.hasPrefix("Searching") {
                return .search(leadingCount(in: sentence) ?? 1)
            }
            return .read(leadingCount(in: sentence) ?? 1)
        default:
            return .command(1)
        }
    }

    private static func leadingCount(in sentence: String) -> Int? {
        for word in sentence.split(separator: " ") {
            if let value = Int(word) { return value }
        }
        return nil
    }
}
