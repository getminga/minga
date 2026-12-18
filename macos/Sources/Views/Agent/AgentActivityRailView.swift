import MingaProtocol
import SwiftUI

/// Groups consecutive non-prose `Thought` and `Tool` steps into one recessed, single-fold rail
/// with a dynamic header, a 5-step rolling active window, and smooth incremental step motion.
struct AgentActivityRailView: View {
    let entries: [ChatMessageEntry]
    let state: AgentChatState
    let isActivePhase: Bool
    let followedByProse: Bool
    var canStop = false
    let sendAction: ViewActionHandler<AgentToolCallCard.Action>?

    @Environment(\.themeColors) private var theme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.motionPaused) private var motionPaused

    static let liveAnimation = Animation.easeOut(duration: 0.12)

    private struct StepMotion: Equatable {
        let id: ChatMessageEntry.ID
        let state: SpineState
    }

    private var reduceMotion: Bool { systemReduceMotion || motionPaused }
    private var activityAnimation: Animation? {
        isWorking && !reduceMotion ? Self.liveAnimation : nil
    }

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

    private var hasSourceOffer: Bool {
        toolEntries.contains {
            switch $0 {
            case .toolCall(_, _, _, _, _, _, _, _, _, _, _, _, let sourceOffer, _),
                 .styledToolCall(_, _, _, _, _, _, _, _, _, _, _, _, let sourceOffer, _):
                return sourceOffer != nil
            default:
                return false
            }
        }
    }

    private var hasExpandedToolOutput: Bool {
        toolEntries.contains {
            switch $0 {
            case .toolCall(_, _, _, _, _, let collapsed, _, _, _, _, _, _, _, _),
                 .styledToolCall(_, _, _, _, _, let collapsed, _, _, _, _, _, _, _, _):
                return !collapsed
            default:
                return false
            }
        }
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

    private var showsWorkingFooter: Bool {
        isActivePhase && liveThinkingEntry == nil && !toolEntries.contains {
            let state = Self.spineState(of: $0)
            return state == .waiting || state == .working
        }
    }

    private var isWorking: Bool {
        entries.isEmpty || isActivePhase || runningToolEntry != nil || liveThinkingEntry != nil
    }

    private var tuckedThoughtCount: Int {
        entries.reduce(0) { count, entry in
            guard case .thinking(let id, _, _, _) = entry else { return count }
            if liveThinkingEntry?.id == id { return count }
            return count + 1
        }
    }

    private var hiddenToolCount: Int {
        max(0, toolEntries.count - ConversationMetrics.railRollingStepLimit)
    }

    private var canToggleRolling: Bool {
        !entries.isEmpty && (hiddenToolCount > 0 || tuckedThoughtCount > 0)
    }

    private var defaultFolded: Bool {
        if entries.isEmpty { return true }
        if isWorking { return false }
        if Self.keepsOpenWhenFinished(entries) { return false }
        if !followedByProse && (hasSourceOffer || hasExpandedToolOutput) { return false }
        return true
    }

    private var choices: AgentChatState.RailChoices {
        guard let firstMessageID = entries.first?.id else { return .init() }
        return state.railChoices(firstMessageID: firstMessageID)
    }

    private var headerInfo: AgentActivityRailSummary.Header {
        AgentActivityRailSummary.compute(
            entries: entries,
            toolEntries: toolEntries,
            isWorking: isWorking,
            liveThinking: liveThinkingEntry != nil,
            runningTool: runningToolEntry,
            hasFailure: hasFailure,
            hasStopped: hasStopped
        )
    }

    var body: some View {
        let info = headerInfo
        let choices = choices
        let folded = choices.foldOverride ?? defaultFolded
        let showAllSteps = choices.showAllSteps
        let visibleTools: ArraySlice<ChatMessageEntry> = folded || showAllSteps
            ? [] : toolEntries.suffix(ConversationMetrics.railRollingStepLimit)
        let shape = RoundedRectangle(cornerRadius: ConversationMetrics.railCornerRadius)
        let animation = activityAnimation
        let movingSteps = if animation != nil && !folded {
            (showAllSteps ? toolEntries[...] : visibleTools).map {
                StepMotion(id: $0.id, state: Self.spineState(of: $0))
            }
        } else { [StepMotion]() }

        VStack(alignment: .leading, spacing: 0) {
            headerBar(info: info, folded: folded, showAllSteps: showAllSteps, visibleTools: visibleTools)

            if !folded && !entries.isEmpty {
                Rectangle()
                    .fill(theme.agentTextFg.opacity(0.11))
                    .frame(height: Spacing.pixel)

                if showAllSteps {
                    expandedBody
                } else {
                    rollingBody(visibleTools: visibleTools)
                }
            }
        }
        .background(shape.fill(theme.agentCodeBg.opacity(0.58)))
        .overlay(
            shape.strokeBorder(theme.agentTextFg.opacity(0.11), lineWidth: Spacing.pixel)
                .allowsHitTesting(false)
        )
        .clipShape(shape)
        .animation(animation, value: movingSteps)
        .animation(animation, value: liveThinkingEntry?.id)
        .animation(animation, value: showsWorkingFooter)
    }

    // MARK: - Header

    private func headerBar(
        info: AgentActivityRailSummary.Header,
        folded: Bool,
        showAllSteps: Bool,
        visibleTools: ArraySlice<ChatMessageEntry>
    ) -> some View {
        HStack(spacing: Spacing.sm) {
            Button {
                guard let firstMessageID = entries.first?.id else { return }
                state.setRailFolded(!folded, firstMessageID: firstMessageID, isWorking: isWorking)
            } label: {
                HStack(spacing: ConversationMetrics.stepMarkGap) {
                    headerMark(state: info.state)
                    Text(info.title)
                        .font(Typography.font(.emphasis, weight: .medium))
                        .foregroundStyle(headerTitleColor(state: info.state))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !entries.isEmpty {
                        Image(systemName: folded ? "chevron.right" : "chevron.down")
                            .font(Typography.font(.small, weight: .medium))
                            .foregroundStyle(info.state == .working ? theme.roleColor(.minga) : theme.agentMutedFg)
                            .opacity(0.8)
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

            let hasHiddenRollingTools = !folded && !showAllSteps && hiddenToolCount > 0
            if info.state == .working, liveThinkingEntry == nil, let runningToolEntry,
               folded || (hasHiddenRollingTools && !visibleTools.contains(where: { $0.id == runningToolEntry.id })),
               let step = Self.toolStep(of: runningToolEntry),
               step.startedAtUnixMs != nil || (canStop && step.stopKey != nil) {
                AgentToolRunningMetadata(startedAtUnixMs: step.startedAtUnixMs, stopKey: canStop ? step.stopKey : nil)
            } else if !info.trailing.isEmpty && !(isWorking && hasHiddenRollingTools) {
                Text(info.trailing)
                    .font(Typography.font(.small).monospacedDigit())
                    .foregroundStyle(theme.agentMutedFg)
                    .fixedSize()
            }

            if !folded && canToggleRolling, let firstMessageID = entries.first?.id {
                Button {
                    state.setRailShowsAllSteps(!showAllSteps, firstMessageID: firstMessageID, isWorking: isWorking)
                } label: {
                    Text(showAllSteps ? "Pin to \(ConversationMetrics.railRollingStepLimit)" : (hiddenToolCount > 0 ? "Show all \(toolEntries.count)" : "Show all"))
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(theme.agentSecondaryFg)
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.hairline)
                        .background(RoundedRectangle(cornerRadius: Radius.sm).fill(theme.agentTextFg.opacity(0.05)))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.sm)
                                .strokeBorder(theme.agentTextFg.opacity(0.14), lineWidth: Spacing.pixel)
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .pointingHandCursor()
            }
        }
        .padding(.horizontal, ConversationMetrics.railPaddingH)
        .padding(.vertical, ConversationMetrics.railHeaderPaddingV)
    }

    private func headerMark(state: SpineState) -> some View {
        Group {
            if state == .done {
                Image(systemName: "checkmark")
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.done).opacity(0.65))
                    .accessibilityLabel(state.accessibilityLabel)
            } else {
                StateMark(state: state)
                    .frame(width: AgentToolCallCard.markSize, height: AgentToolCallCard.markSize)
            }
        }
        .frame(width: ConversationMetrics.stepMarkColumnWidth, height: ConversationMetrics.stepMarkColumnWidth)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: state)
    }

    private func headerTitleColor(state: SpineState) -> Color {
        switch state {
        case .working: return theme.roleColor(.minga)
        case .failed: return theme.roleColor(.failure)
        case .done, .stopped, .needsYou, .waiting: return theme.agentSecondaryFg
        }
    }

    // MARK: - Bodies

    private func rollingBody(visibleTools: ArraySlice<ChatMessageEntry>) -> some View {
        let showWaitingRow = showsWorkingFooter
        let scrollTailID: String? = {
            if showWaitingRow { return "rail-working-tail" }
            if let live = liveThinkingEntry { return "entry-\(live.id)" }
            if let last = visibleTools.last { return "entry-\(last.id)" }
            return nil
        }()

        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    ForEach(visibleTools) { entry in
                        railEntryView(entry, liveThinking: false)
                            .id("entry-\(entry.id)")
                            .transition(rowTransition)
                    }
                    if let live = liveThinkingEntry {
                        railEntryView(live, liveThinking: true)
                            .id("entry-\(live.id)")
                            .transition(rowTransition)
                    }
                    if showWaitingRow {
                        workingFooterRow
                            .id("rail-working-tail")
                            .transition(rowTransition)
                    }
                }
                .padding(.horizontal, ConversationMetrics.railPaddingH)
                .padding(.top, ConversationMetrics.railBodyPaddingTop)
                .padding(.bottom, ConversationMetrics.railBodyPaddingBottom)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: ConversationMetrics.railRollingMaxHeight)
            .onChange(of: scrollTailID, initial: true) { previous, id in
                guard let id else { return }
                withAnimation(previous == id ? nil : activityAnimation) {
                    proxy.scrollTo(id, anchor: .bottom)
                }
            }
        }
    }

    private var expandedBody: some View {
        let showWaitingRow = showsWorkingFooter
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(entries) { entry in
                let isLive = liveThinkingEntry?.id == entry.id
                railEntryView(entry, liveThinking: isLive)
                    .transition(rowTransition)
            }
            if showWaitingRow {
                workingFooterRow
                    .transition(rowTransition)
            }
        }
        .padding(.horizontal, ConversationMetrics.railPaddingH)
        .padding(.top, ConversationMetrics.railBodyPaddingTop)
        .padding(.bottom, ConversationMetrics.railBodyPaddingBottom)
        .frame(maxWidth: .infinity, alignment: .leading)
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
                        .font(Typography.font(.emphasis, weight: .medium))
                        .foregroundStyle(theme.roleColor(.minga))
                    Spacer(minLength: 0)
                }
                .frame(minHeight: ConversationMetrics.thinkingHeaderMinHeight)

                if !text.isEmpty {
                    Text(AgentConversationList.lastLines(of: text, count: AgentConversationList.liveThinkingLines))
                        .font(Typography.font(.emphasis))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .textSelection(.enabled)
                        .lineSpacing(ConversationMetrics.thinkingLineSpacing)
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

    private var workingFooterRow: some View {
        HStack(spacing: ConversationMetrics.stepMarkGap) {
            StateMark(state: .working)
                .frame(width: AgentToolCallCard.markSize, height: AgentToolCallCard.markSize)
                .frame(width: ConversationMetrics.stepMarkColumnWidth, height: ConversationMetrics.stepMarkColumnWidth)
            Text("\(SpineState.working.word)…")
                .font(Typography.font(.emphasis, weight: .medium))
                .foregroundStyle(theme.roleColor(.minga))
            Spacer(minLength: 0)
        }
        .frame(minHeight: ConversationMetrics.railRowMinHeight)
    }

    static func keepsOpenWhenFinished(_ entries: some Sequence<ChatMessageEntry>) -> Bool {
        entries.contains { entry in
            let state = spineState(of: entry)
            if state == .failed || state == .stopped { return true }
            guard let step = toolStep(of: entry) else { return false }
            return step.folderRecovery != nil || (state == .done && step.diffCounts != nil)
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
    }

    static func compute(
        entries: [ChatMessageEntry],
        toolEntries: [ChatMessageEntry],
        isWorking: Bool,
        liveThinking: Bool,
        runningTool: ChatMessageEntry?,
        hasFailure: Bool,
        hasStopped: Bool
    ) -> Header {
        if entries.isEmpty {
            return Header(title: "\(SpineState.working.word)…", trailing: "", state: .working)
        }

        if isWorking {
            let stepCount = toolEntries.count
            let trailing = stepCount > 0 ? "\(stepCount) \(stepCount == 1 ? "step" : "steps")" : ""
            if liveThinking {
                return Header(title: "Thinking…", trailing: trailing, state: .working)
            }
            if let runningTool {
                let sentence = activePhrase(for: runningTool)
                return Header(title: sentence, trailing: trailing, state: .working)
            }
            return Header(title: "\(SpineState.working.word)…", trailing: trailing, state: .working)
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

    private static func activePhrase(for entry: ChatMessageEntry) -> String {
        let (name, sentence, _) = toolMetadata(entry)
        let raw = sentence.isEmpty ? name : sentence
        let (verb, target) = AgentToolCallCard.splitSentence(raw)
        let combined = target.isEmpty ? verb : "\(verb) \(target)"
        return combined.hasSuffix("…") ? combined : "\(combined)…"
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
