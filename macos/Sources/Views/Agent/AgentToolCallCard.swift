import SwiftUI
import MingaProtocol

/// One tool call in the conversation: the BEAM's state mark and sentence, then elapsed time and any line counts
/// or stop hint. When the BEAM kept full output, an icon reads it. Clicking the step toggles
/// its output; a call that failed arrives with its output open. An offered folder recovery stays below the step.
public struct AgentToolCallCard: View {
    public enum Action: Equatable, Sendable {
        case toggle(messageID: UInt32)
        case readRetainedOutput(messageID: UInt32, offer: Wire.RetainedOutputOffer)
        case openSource(messageID: UInt32, offer: Wire.TranscriptSourceOffer)
        case folderRecovery(messageID: UInt32, offer: Wire.FolderRecoveryOffer)
    }

    public init(messageID: Int, name: String, summary: String, status: UInt8 = 0, isError: Bool = false, step: Wire.ToolStep, collapsed: Bool, autoApprovedScope: UInt8, result: String? = nil, resultLines: [[Wire.StyledTextRun]]? = nil, previewLines: [String], retainedOutputOffer: Wire.RetainedOutputOffer? = nil, sourceOffer: Wire.TranscriptSourceOffer? = nil, durationMs: UInt32 = 0, insideRail: Bool = false, canStop: Bool = false, sendAction: ViewActionHandler<Action>?) {
        self.durationMs = durationMs
        self.messageID = messageID
        self.name = name
        self.summary = summary
        self.status = status
        self.isError = isError
        self.step = step
        self.collapsed = collapsed
        self.autoApprovedScope = autoApprovedScope
        self.result = result
        self.resultLines = resultLines
        self.previewLines = previewLines
        self.retainedOutputOffer = retainedOutputOffer
        self.sourceOffer = sourceOffer
        self.insideRail = insideRail
        self.canStop = canStop
        self.sendAction = sendAction
    }
    public let messageID: Int
    public let name: String
    public let summary: String
    public let status: UInt8
    public let isError: Bool
    public let step: Wire.ToolStep
    public let collapsed: Bool
    public let autoApprovedScope: UInt8
    public let result: String?
    public let resultLines: [[Wire.StyledTextRun]]?
    public let previewLines: [String]
    public let retainedOutputOffer: Wire.RetainedOutputOffer?
    public let sourceOffer: Wire.TranscriptSourceOffer?
    /// How long the call ran, as the BEAM measured it; 0 when it has not finished or was never run.
    public let durationMs: UInt32
    /// Whether this step sits inside a grouped activity rail.
    public let insideRail: Bool
    private let canStop: Bool
    @Environment(\.themeColors) private var theme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.motionPaused) private var motionPaused
    @State private var isRowHovered = false
    public let sendAction: ViewActionHandler<Action>?

    private var reduceMotion: Bool { systemReduceMotion || motionPaused }

    /// The state the BEAM drew the step in, falling back to legacy status/isError when `step.state` is 0.
    nonisolated public static func resolvedState(step: Wire.ToolStep, status: UInt8, isError: Bool) -> SpineState {
        if let explicit = SpineState(wire: step.state) {
            return explicit
        }
        if isError || status == 2 { return .failed }
        if status == 1 { return .done }
        return .working
    }

    /// The resolved state for this step row.
    private var state: SpineState { Self.resolvedState(step: step, status: status, isError: isError) }

    /// The sentence, falling back to the tool's name and arguments for a BEAM that sent none.
    private var sentence: String {
        if !step.text.isEmpty { return step.text }
        return summary.isEmpty ? name : "\(name) \(summary)"
    }

    private var fullCommandDetail: String? {
        guard Self.isCommandTool(name) else { return nil }
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expectedLine = "$ \(trimmed)"
        if previewLines.isEmpty {
            let parts = Self.splitSentenceParts(sentence, toolName: name)
            if trimmed.contains("\n") || trimmed != parts.target {
                return expectedLine
            }
            return nil
        }
        // Only replace a preview line clipped at ToolApproval's 300-char cap; keep complete literal previews intact.
        if let first = previewLines.first, first.hasPrefix("$ "), first.hasSuffix("..."), first.count == 300 {
            return expectedLine
        }
        return nil
    }

    private var expandedPreviewLines: [String] {
        guard let fullLine = fullCommandDetail else { return previewLines }
        if previewLines.first?.hasPrefix("$ ") == true {
            return [fullLine] + Array(previewLines.dropFirst())
        }
        return [fullLine] + previewLines
    }

    private var hasResult: Bool { result?.isEmpty == false || resultLines?.isEmpty == false }
    private var hasExpandableDetail: Bool { hasResult || !expandedPreviewLines.isEmpty }

    /// The mark is a shape, which takes all the room it is offered, so the step gives it the modeline mark's size.
    static let markSize: CGFloat = Typography.Step.caption.rawValue

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let sourceOffer {
                sourceStepRow(sourceOffer)
            } else {
                HStack(alignment: .center, spacing: Spacing.sm) {
                    HStack(alignment: .center, spacing: insideRail ? Spacing.sm : ConversationMetrics.stepMarkGap) {
                        stepMark
                        stepText
                        if insideRail, state == .done, let counts = step.diffCounts {
                            AgentLineDiffCountLabel(counts: counts, insideRail: true)
                                .padding(.leading, Spacing.xs)
                        }
                        if hasExpandableDetail && !collapsed && sendAction != nil {
                            resultChevron
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: insideRail ? ConversationMetrics.railRowMinHeight : ConversationMetrics.toolStepMinHeight)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(state.word): \(sentence)")
                    .accessibilityActions {
                        if let offer = retainedOutputOffer, let sendAction, let id = UInt32(exactly: messageID), id != 0 {
                            Button(name == "background_job" ? "View output" : "Read retained output") {
                                sendAction(.readRetainedOutput(messageID: id, offer: offer))
                            }
                        }
                    }
                    .onTapGesture { toggleResult() }
                    rowTrailing
                }
                .onHover { isRowHovered = $0 }
                .background {
                    if state == .working && insideRail {
                        RoundedRectangle(cornerRadius: Radius.md)
                            .fill(theme.roleColor(.minga).opacity(0.09))
                            .padding(.horizontal, -Spacing.sm)
                    }
                }
            }

            if let offer = step.folderRecovery, let sendAction, let id = UInt32(exactly: messageID), id != 0 {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                    Button {
                        sendAction(.folderRecovery(messageID: id, offer: offer))
                    } label: {
                        Text(offer.label)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(theme.accent)
                    }
                    .buttonStyle(.borderless)
                    .font(Typography.font(.body, weight: .medium))
                    .accessibilityIdentifier("agent-folder-recovery-\(id)")
                    .accessibilityHint(Text(offer.keyHint))
                    .layoutPriority(1)

                    if !offer.keyHint.isEmpty {
                        Text(offer.keyHint)
                            .font(Typography.font(.body, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.agentMutedFg)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.leading, ConversationMetrics.stepMarkColumnWidth + ConversationMetrics.stepMarkGap)
            }

            if !collapsed {
                expandedDetail
            }
        }
    }

    private var stepMark: some View {
        Group {
            if state == .done && insideRail {
                Image(systemName: "checkmark")
                    .font(Typography.font(.caption, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.done).opacity(0.65))
                    .accessibilityLabel(state.accessibilityLabel)
            } else {
                StateMark(state: state)
                    .frame(width: Self.markSize, height: Self.markSize)
            }
        }
        .frame(width: ConversationMetrics.stepMarkColumnWidth, height: ConversationMetrics.stepMarkColumnWidth)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: state)
    }

    private var stepText: some View {
        let parts = Self.splitSentenceParts(sentence, toolName: name)
        return Group {
            if parts.isCommand && !parts.target.isEmpty {
                let verbWeight: Font.Weight = (insideRail || state == .working || state == .failed) ? .medium : .regular
                let baseStep: Typography.Step = insideRail ? .body : .emphasis
                let verbColor = Self.verbColor(for: state, theme: theme, insideRail: insideRail)
                if step.folderRecovery == nil {
                    AgentInlineCodeCommandText(
                        parts: parts,
                        verbFont: Typography.font(baseStep, weight: verbWeight),
                        verbColor: verbColor,
                        codeFont: Typography.relative(to: baseStep.rawValue, scale: ConversationMetrics.inlineCodeScale, design: .monospaced),
                        theme: theme,
                        truncationMode: .middle
                    )
                } else {
                    Self.wrappingCommandText(parts: parts, baseStep: baseStep, verbWeight: verbWeight, verbColor: verbColor, theme: theme)
                        .textRenderer(InlineCodePillTextRenderer(fillColor: theme.agentCodeBg, borderColor: theme.agentTextFg.opacity(InlineCodePillTextRenderer.borderOpacity)))
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(Self.styledSentence(sentence, state: state, theme: theme, insideRail: insideRail, toolName: name))
                    .lineLimit(step.folderRecovery == nil ? 1 : nil)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: step.folderRecovery != nil)
            }
        }
        .contentTransition(.identity)
        .transaction { $0.animation = nil }
        .layoutPriority(1)
    }

    struct ToolSentenceParts: Equatable, Sendable {
        let verb: String
        let target: String
        let suffix: String
        let isCommand: Bool
    }

    static func isCommandTool(_ name: String) -> Bool {
        switch name.trimmingCharacters(in: .whitespaces).lowercased() {
        case "shell", "bash", "run_command": true
        default: false
        }
    }

    private static func verbColor(for state: SpineState, theme: ThemeColors, insideRail: Bool) -> Color {
        switch state {
        case .working: theme.roleColor(.minga)
        case .failed: theme.roleColor(.failure)
        case .done, .stopped, .needsYou, .waiting:
            insideRail ? theme.agentTextFg : theme.agentSecondaryFg
        }
    }

    private static func wrappingCommandText(parts: ToolSentenceParts, baseStep: Typography.Step, verbWeight: Font.Weight, verbColor: Color, theme: ThemeColors) -> Text {
        var verbAttr = AttributedString(parts.verb + " ")
        verbAttr.font = Typography.font(baseStep, weight: verbWeight)
        verbAttr.foregroundColor = verbColor
        InlineCodeSpacing.applyingKern(&verbAttr, beforeCode: true)

        let tightFollow = !parts.suffix.isEmpty && InlineCodeSpacing.startsWithNonWhitespace(parts.suffix)
        let extraGap: CGFloat = tightFollow ? 1.5 : 0
        var targetAttr = AttributedString(parts.target)
        targetAttr.font = Typography.relative(to: baseStep.rawValue, scale: ConversationMetrics.inlineCodeScale, design: .monospaced)
        targetAttr.foregroundColor = theme.roleColor(.done)
        InlineCodeSpacing.applyingKern(&targetAttr, trailingKern: InlineCodePillTextRenderer.horizontalPad + extraGap)

        let combined = Text("\(Text(verbAttr))\(Text(targetAttr).customAttribute(InlineCodePillAttribute(bgColor: nil, extraTrailingGap: extraGap)))")
        guard !parts.suffix.isEmpty else { return combined }
        var suffixAttr = AttributedString(parts.suffix)
        suffixAttr.font = Typography.font(baseStep, weight: verbWeight)
        suffixAttr.foregroundColor = verbColor
        return Text("\(combined)\(Text(suffixAttr))")
    }

    static func styledSentence(_ sentence: String, state: SpineState, theme: ThemeColors, insideRail: Bool = false, toolName: String = "") -> AttributedString {
        let parts = Self.splitSentenceParts(sentence, toolName: toolName)
        let verbWeight: Font.Weight = (insideRail || state == .working || state == .failed) ? .medium : .regular
        let baseStep: Typography.Step = insideRail ? .body : .emphasis
        let verbColor = Self.verbColor(for: state, theme: theme, insideRail: insideRail)
        let targetColor: Color = switch state {
        case .working: verbColor
        case .failed: verbColor
        case .done, .stopped, .needsYou, .waiting:
            insideRail ? theme.agentTextFg.opacity(0.48) : theme.agentMutedFg
        }

        var result = AttributedString(parts.verb)
        result.font = Typography.font(baseStep, weight: verbWeight)
        result.foregroundColor = verbColor

        if !parts.target.isEmpty {
            if parts.isCommand {
                var spaceAttr = AttributedString(" ")
                spaceAttr.font = Typography.font(baseStep, weight: verbWeight)
                spaceAttr.foregroundColor = verbColor
                result += spaceAttr

                var targetAttr = AttributedString(parts.target)
                targetAttr.font = Typography.relative(to: baseStep.rawValue, scale: ConversationMetrics.inlineCodeScale, design: .monospaced)
                targetAttr.foregroundColor = theme.roleColor(.done)
                targetAttr.backgroundColor = theme.agentCodeBg
                result += targetAttr
            } else {
                var targetAttr = AttributedString(" " + parts.target)
                targetAttr.font = Typography.font(insideRail ? .small : .body, design: .monospaced)
                targetAttr.foregroundColor = targetColor
                result += targetAttr
            }
        }

        if !parts.suffix.isEmpty {
            var suffixAttr = AttributedString(parts.suffix)
            suffixAttr.font = Typography.font(baseStep, weight: verbWeight)
            suffixAttr.foregroundColor = verbColor
            result += suffixAttr
        }

        return result
    }

    private static let knownVerbPrefixes: [String] = [
        "Approval expired for ",
        "Stopped while ",
        "Applying a diff to ",
        "Applied a diff to ",
        "Asking you a question",
        "Asked you a question",
        "Searching for ",
        "Searched for ",
        "Managing task ",
        "Managed task ",
        "You denied ",
        "Couldn’t ",
        "Could not ",
        "Reading ",
        "Writing ",
        "Editing ",
        "Deleting ",
        "Listing ",
        "Finding ",
        "Fetching ",
        "Running ",
        "Staging ",
        "Committing ",
        "Starting ",
        "Read ",
        "Wrote ",
        "Edited ",
        "Deleted ",
        "Listed ",
        "Found ",
        "Fetched ",
        "Ran ",
        "Staged ",
        "Committed ",
        "Started "
    ]

    private static let compoundClausePrefixes: [String] = [
        "Approval expired for ",
        "Stopped before ",
        "Stopped while ",
        "Waiting to ",
        "You denied ",
        "Couldn’t ",
        "Could not "
    ]

    private static let innerVerbPrefixes: [String] = [
        "applying a diff to ",
        "apply a diff to ",
        "searching for ",
        "search for ",
        "managing task ",
        "manage task ",
        "reading ",
        "writing ",
        "editing ",
        "deleting ",
        "listing ",
        "finding ",
        "fetching ",
        "running ",
        "staging ",
        "committing ",
        "starting ",
        "read ",
        "write ",
        "edit ",
        "delete ",
        "list ",
        "find ",
        "fetch ",
        "run ",
        "stage ",
        "commit ",
        "start "
    ]

    /// Splits a BEAM-authored tool sentence into its verb phrase and target, stripping enclosing backticks around shell commands.
    static func splitSentence(_ sentence: String) -> (verb: String, target: String) {
        let parts = splitSentenceParts(sentence)
        let extracted = extractBacktickedTarget(parts.target)
        return (parts.verb, extracted.target + extracted.suffix + parts.suffix)
    }

    /// Splits a BEAM-authored tool sentence into verb, literal target, trailing status suffix, and whether the target is a shell command.
    static func splitSentenceParts(_ sentence: String, toolName: String = "") -> ToolSentenceParts {
        let trimmed = sentence.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return ToolSentenceParts(verb: "", target: "", suffix: "", isCommand: false)
        }

        let commandTool = isCommandTool(toolName)

        for prefix in compoundClausePrefixes where trimmed.hasPrefix(prefix) {
            let afterCompound = String(trimmed.dropFirst(prefix.count))
            for inner in innerVerbPrefixes {
                let bareInner = inner.trimmingCharacters(in: .whitespaces)
                if afterCompound == bareInner {
                    return ToolSentenceParts(verb: trimmed, target: "", suffix: "", isCommand: false)
                }
                if afterCompound.hasPrefix(inner) {
                    let verb = prefix + bareInner
                    let rawTarget = String(afterCompound.dropFirst(inner.count))
                    return makeSentenceParts(verb: verb, rawTarget: rawTarget, commandTool: commandTool)
                }
            }
            return makeSentenceParts(
                verb: prefix.trimmingCharacters(in: .whitespaces),
                rawTarget: afterCompound,
                commandTool: commandTool
            )
        }

        for prefix in knownVerbPrefixes where trimmed.hasPrefix(prefix) {
            if prefix.hasSuffix(" ") {
                let verb = String(prefix.dropLast())
                let rawTarget = String(trimmed.dropFirst(prefix.count))
                return makeSentenceParts(verb: verb, rawTarget: rawTarget, commandTool: commandTool)
            }
            return ToolSentenceParts(verb: prefix, target: "", suffix: "", isCommand: false)
        }

        if let space = trimmed.firstIndex(of: " ") {
            let verb = String(trimmed[..<space])
            let rawTarget = String(trimmed[trimmed.index(after: space)...]).trimmingCharacters(in: .whitespaces)
            return makeSentenceParts(verb: verb, rawTarget: rawTarget, commandTool: commandTool)
        }

        return ToolSentenceParts(verb: trimmed, target: "", suffix: "", isCommand: false)
    }

    private static func makeSentenceParts(verb: String, rawTarget: String, commandTool: Bool) -> ToolSentenceParts {
        if !commandTool {
            let target = rawTarget.trimmingCharacters(in: .whitespaces)
            return ToolSentenceParts(verb: verb, target: target, suffix: "", isCommand: false)
        }
        let extracted = extractBacktickedTarget(rawTarget)
        let isEmptyTarget = extracted.target.trimmingCharacters(in: .whitespaces).isEmpty
        if isEmptyTarget {
            return ToolSentenceParts(verb: verb, target: "", suffix: extracted.suffix, isCommand: false)
        }
        return ToolSentenceParts(
            verb: verb,
            target: extracted.target,
            suffix: extracted.suffix,
            isCommand: true
        )
    }

    private static func extractBacktickedTarget(_ text: String) -> (target: String, suffix: String, wasBackticked: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("`") else { return (trimmed, "", false) }
        let start = trimmed.index(after: trimmed.startIndex)
        guard let closing = trimmed[start...].lastIndex(of: "`") else { return (trimmed, "", false) }
        let suffix = String(trimmed[trimmed.index(after: closing)...])
        guard suffix.isEmpty || suffix.hasPrefix(" · ") else { return (trimmed, "", false) }
        let inner = String(trimmed[start..<closing])
        return (inner, suffix, true)
    }

    private var resultChevron: some View {
        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
            .font(Typography.font(.small, weight: .medium))
            .foregroundStyle(theme.agentMutedFg)
    }

    /// The filename is a sibling of the result controls, never inside their tap target.
    private func sourceStepRow(_ offer: Wire.TranscriptSourceOffer) -> some View {
        HStack(alignment: .center, spacing: Spacing.xs) {
            HStack(alignment: .center, spacing: ConversationMetrics.stepMarkGap) {
                stepMark
                stepText
            }
            .fixedSize()
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(state.word): \(sentence)")
            .onTapGesture { toggleResult() }

            Button {
                if let id = UInt32(exactly: messageID), id != 0 {
                    sendAction?(.openSource(messageID: id, offer: offer))
                }
            } label: {
                Text(offer.label)
                    .underline()
                    .font(Typography.font(insideRail ? .body : .emphasis))
                    .foregroundStyle(theme.accent)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .disabled(sendAction == nil)
            .accessibilityLabel("Open \(offer.label) in editor")
            .accessibilityIdentifier("agent-transcript-source-\(messageID)")
            .layoutPriority(1)

            if hasExpandableDetail && sendAction != nil {
                Button { toggleResult() } label: { resultChevron }
                    .buttonStyle(.plain)
                    .accessibilityLabel(collapsed ? "Expand result" : "Collapse result")
            }
            if insideRail, state == .done, let counts = step.diffCounts {
                AgentLineDiffCountLabel(counts: counts, insideRail: true)
                    .padding(.leading, Spacing.xs)
            }
            Spacer(minLength: 0)
            rowTrailing
        }
        .frame(minHeight: insideRail ? ConversationMetrics.railRowMinHeight : ConversationMetrics.toolStepMinHeight)
        .onHover { isRowHovered = $0 }
        .accessibilityActions {
            if let offer = retainedOutputOffer, let sendAction, let id = UInt32(exactly: messageID), id != 0 {
                Button(name == "background_job" ? "View output" : "Read retained output") {
                    sendAction(.readRetainedOutput(messageID: id, offer: offer))
                }
            }
        }
    }

    /// Both the plain and source-linked rows reserve the trailing edge for status and line counts.
    @ViewBuilder
    private var rowTrailing: some View {
        if let offer = retainedOutputOffer, let sendAction, let id = UInt32(exactly: messageID), id != 0 {
            if name == "background_job" {
                Button { sendAction(.readRetainedOutput(messageID: id, offer: offer)) } label: {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(Typography.font(.small))
                        Text("View output")
                            .font(Typography.font(.small, weight: .medium))
                    }
                    .foregroundStyle(theme.agentSecondaryFg)
                    .padding(.horizontal, Spacing.sm)
                    .frame(height: ConversationMetrics.toolActionChipHeight)
                    .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentTextFg.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(theme.agentTextFg.opacity(0.14), lineWidth: Spacing.pixel))
                    .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                }
                .buttonStyle(.plain)
                .help("View output")
                .accessibilityLabel("View output")
            } else if !insideRail {
                Button { sendAction(.readRetainedOutput(messageID: id, offer: offer)) } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.agentSecondaryFg)
                        .padding(.horizontal, Spacing.sm)
                        .frame(height: ConversationMetrics.toolActionChipHeight)
                        .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentTextFg.opacity(0.08)))
                        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(theme.agentTextFg.opacity(0.14), lineWidth: Spacing.pixel))
                        .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                }
                .buttonStyle(.plain)
                .help("Read retained output")
                .accessibilityLabel("Read retained output")
            } else {
                Button { sendAction(.readRetainedOutput(messageID: id, offer: offer)) } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(Typography.font(.small))
                        .foregroundStyle(isRowHovered ? theme.agentSecondaryFg : theme.agentMutedFg)
                        .frame(width: ConversationMetrics.railRowMinHeight, height: ConversationMetrics.toolActionChipHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Read retained output")
                .accessibilityLabel("Read retained output")
            }
        }
        if state == .working {
            AgentToolRunningMetadata(startedAtUnixMs: step.startedAtUnixMs, stopKey: canStop ? step.stopKey : nil, insideRail: insideRail)
        } else if let duration = Self.durationLabel(durationMs) {
            Text(duration)
                .font(Typography.font(insideRail ? .small : .body).monospacedDigit())
                .foregroundStyle(theme.agentMutedFg)
                .fixedSize()
                .accessibilityLabel("took \(duration)")
        }
        if !insideRail, state == .done, let counts = step.diffCounts {
            AgentLineDiffCountLabel(counts: counts, insideRail: false)
        }
    }

    /// "0.1 s", "3.4 s", "12 s" or "2 min 5 s"; nil for no measured time.
    static func durationLabel(_ milliseconds: UInt32) -> String? {
        guard milliseconds > 0 else { return nil }
        let seconds = Double(milliseconds) / 1000
        if seconds < 10 { return String(format: "%.1f s", max(seconds, 0.1)) }
        let whole = Int(seconds.rounded())
        if whole < 60 { return "\(whole) s" }
        return whole % 60 == 0 ? "\(whole / 60) min" : "\(whole / 60) min \(whole % 60) s"
    }

    private func toggleResult() {
        if hasExpandableDetail, let id = UInt32(exactly: messageID), id != 0 {
            sendAction?(.toggle(messageID: id))
        }
    }

    // MARK: - Expanded output

    @ViewBuilder
    private var expandedDetail: some View {
        let allPreviewLines = expandedPreviewLines
        let visiblePreviewLines = fullCommandDetail != nil ? allPreviewLines : Array(allPreviewLines.prefix(8))

        if !visiblePreviewLines.isEmpty || hasResult {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if !visiblePreviewLines.isEmpty {
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(visiblePreviewLines.enumerated()), id: \.offset) { _, line in
                                Text(verbatim: line)
                                    .font(Typography.font(.body, design: .monospaced))
                                    .foregroundStyle(previewLineColor(line))
                                    .lineSpacing(ConversationMetrics.monoOutputLineSpacing)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .modernOverlayScrollbars()
                    }
                }

                if hasResult {
                    ViewThatFits(in: .vertical) {
                        ScrollView(.horizontal) {
                            resultContent
                                .modernOverlayScrollbars()
                        }
                        ScrollView([.horizontal, .vertical]) {
                            resultContent
                                .modernOverlayScrollbars()
                        }
                        .frame(maxHeight: ConversationMetrics.toolOutputMaxHeight)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Spacing.md)
            .padding(.horizontal, ConversationMetrics.insetCodePaddingH)
            .background(
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(state == .failed ? theme.roleColor(.failure).opacity(0.075) : theme.agentCodeBg)
            )
            .overlay {
                if state == .failed {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .strokeBorder(theme.roleColor(.failure).opacity(0.28), lineWidth: Spacing.pixel)
                }
            }
            .padding(.leading, ConversationMetrics.stepMarkColumnWidth + ConversationMetrics.stepMarkGap)
        }
    }

    @ViewBuilder
    private var resultContent: some View {
        if let lines = resultLines, !lines.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, runs in
                    AgentStyledLine(runs: runs, baseFontSize: Typography.Step.body.rawValue, monospaced: true, allowHorizontalScroll: false)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        } else if let text = result, !text.isEmpty {
            Text(text)
                .font(Typography.font(.body, design: .monospaced))
                .foregroundStyle(theme.agentSecondaryFg)
                .lineSpacing(ConversationMetrics.monoOutputLineSpacing)
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    // A diff preview keeps its add and remove roles; any other line is secondary text.
    private func previewLineColor(_ line: String) -> Color {
        if line.hasPrefix("+") { return theme.roleColor(.done) }
        if line.hasPrefix("-") { return theme.roleColor(.failure) }
        return theme.agentSecondaryFg
    }
}

/// Renders a tool verb, its literal command inside the chat inline-code pill, and any trailing status suffix.
/// Keeps the verb, suffix, and surrounding affordances readable at narrow widths by truncating only the command pill.
struct AgentInlineCodeCommandText: View {
    let parts: AgentToolCallCard.ToolSentenceParts
    let verbFont: Font
    let verbColor: Color
    let codeFont: Font
    let theme: ThemeColors
    var truncationMode: Text.TruncationMode = .middle

    var body: some View {
        let pillShape = RoundedRectangle(cornerRadius: Radius.sm)
        let trimmedSuffix = parts.suffix.trimmingCharacters(in: .whitespaces)
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(verbatim: parts.verb)
                .font(verbFont)
                .foregroundStyle(verbColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Text(verbatim: parts.target)
                .font(codeFont)
                .foregroundStyle(theme.roleColor(.done))
                .lineLimit(1)
                .truncationMode(truncationMode)
                .padding(.horizontal, InlineCodePillTextRenderer.horizontalPad)
                .padding(.vertical, InlineCodePillTextRenderer.verticalPad)
                .background(pillShape.fill(theme.agentCodeBg))
                .overlay(
                    pillShape.strokeBorder(
                        theme.agentTextFg.opacity(InlineCodePillTextRenderer.borderOpacity),
                        lineWidth: InlineCodePillTextRenderer.borderWidth
                    )
                )
                .padding(.leading, Spacing.xs)
                .layoutPriority(0)

            if !trimmedSuffix.isEmpty {
                Text(verbatim: trimmedSuffix)
                    .font(verbFont)
                    .foregroundStyle(verbColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.leading, trimmedSuffix == "…" ? Spacing.hairline : Spacing.xs)
            }
        }
    }
}

/// The transcript's shared add/remove label. Unlike a preview, this shows the complete diff's counts.
struct AgentLineDiffCountLabel: View {
    let counts: Wire.LineDiffCounts
    var insideRail: Bool = false
    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: insideRail ? Spacing.sm : Spacing.xs) {
            if insideRail {
                Text("+\(counts.added)")
                    .foregroundStyle(theme.roleColor(.done))
                    .padding(.horizontal, Spacing.xs)
                    .padding(.vertical, Spacing.pixel)
                    .background(theme.roleColor(.done).opacity(0.14), in: RoundedRectangle(cornerRadius: Radius.sm))
            } else {
                Text("+\(counts.added)").foregroundStyle(theme.roleColor(.done))
            }
            Text("−\(counts.removed)").foregroundStyle(theme.roleColor(.failure))
        }
        .font(Typography.font(insideRail ? .small : .body, design: insideRail ? .monospaced : .default).monospacedDigit())
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(counts.added) lines added, \(counts.removed) lines removed")
    }
}

/// This timeline redraws only its clock, not the step row or the conversation.
struct AgentToolRunningMetadata: View {
    let startedAtUnixMs: UInt64?
    let stopKey: String?
    var insideRail: Bool = false
    @Environment(\.themeColors) private var theme

    var body: some View {
        let step: Typography.Step = insideRail ? .small : .body
        if startedAtUnixMs != nil || stopKey != nil {
            HStack(spacing: Spacing.xs) {
                if let startedAtUnixMs {
                    let start = Date(timeIntervalSince1970: Double(startedAtUnixMs) / 1_000)
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        let age = Self.elapsedLabel(start: start, now: context.date)
                        Text(age)
                            .monospacedDigit()
                            .accessibilityLabel("Elapsed \(age)")
                    }
                }
                if let stopKey {
                    if startedAtUnixMs != nil {
                        Text("·").accessibilityHidden(true)
                    }
                    Text(stopKey)
                        .font(Typography.font(step, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.accent)
                    Text("stop")
                }
            }
            .font(Typography.font(step))
            .foregroundStyle(theme.agentMutedFg)
            .fixedSize()
            .accessibilityElement(children: .combine)
        }
    }

    static func elapsedLabel(start: Date, now: Date) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(start)))
        if seconds < 60 { return "\(seconds) s" }
        return seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds / 60) min \(seconds % 60) s"
    }
}
