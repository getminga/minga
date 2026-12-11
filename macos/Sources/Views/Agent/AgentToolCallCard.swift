import SwiftUI
import MingaProtocol

/// One tool call in the conversation, on one row: the BEAM's state mark and sentence, then how long a finished call took
/// and, when the BEAM kept its full output, an icon that reads it. A running call's mark turns. Clicking the step toggles
/// its output; a call that failed arrives with its output open. An offered folder recovery stays below the step.
public struct AgentToolCallCard: View {
    public enum Action: Equatable, Sendable {
        case toggle(messageID: UInt32)
        case readRetainedOutput(messageID: UInt32, offer: Wire.RetainedOutputOffer)
        case openSource(messageID: UInt32, offer: Wire.TranscriptSourceOffer)
        case folderRecovery(messageID: UInt32, offer: Wire.FolderRecoveryOffer)
    }

    public init(messageID: Int, name: String, summary: String, step: Wire.ToolStep, collapsed: Bool, autoApprovedScope: UInt8, result: String? = nil, resultLines: [[Wire.StyledTextRun]]? = nil, previewLines: [String], retainedOutputOffer: Wire.RetainedOutputOffer? = nil, sourceOffer: Wire.TranscriptSourceOffer? = nil, durationMs: UInt32 = 0, sendAction: ViewActionHandler<Action>?) {
        self.durationMs = durationMs
        self.messageID = messageID
        self.name = name
        self.summary = summary
        self.step = step
        self.collapsed = collapsed
        self.autoApprovedScope = autoApprovedScope
        self.result = result
        self.resultLines = resultLines
        self.previewLines = previewLines
        self.retainedOutputOffer = retainedOutputOffer
        self.sourceOffer = sourceOffer
        self.sendAction = sendAction
    }
    public let messageID: Int
    public let name: String
    public let summary: String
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
    @Environment(\.themeColors) private var theme
    public let sendAction: ViewActionHandler<Action>?

    /// The state the BEAM drew the step in; an unknown byte draws as working rather than inventing a word.
    private var state: SpineState { SpineState(wire: step.state) ?? .working }

    /// The sentence, falling back to the tool's name and arguments for a BEAM that sent none.
    private var sentence: String {
        if !step.text.isEmpty { return step.text }
        return summary.isEmpty ? name : "\(name) \(summary)"
    }

    private var hasResult: Bool { result?.isEmpty == false || resultLines?.isEmpty == false }

    /// The mark is a shape, which takes all the room it is offered, so the step gives it the modeline mark's size.
    static let markSize: CGFloat = Typography.Step.caption.rawValue

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let sourceOffer {
                sourceStepRow(sourceOffer)
            } else {
                HStack(alignment: .center, spacing: Spacing.sm) {
                    HStack(alignment: .center, spacing: ConversationMetrics.stepMarkGap) {
                        stepMark
                        stepText
                        if hasResult && sendAction != nil {
                            resultChevron
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: ConversationMetrics.toolStepMinHeight)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(state.word): \(sentence)")
                    .onTapGesture { toggleResult() }
                    rowTrailing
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
        StateMark(state: state)
            .frame(width: Self.markSize, height: Self.markSize)
            .frame(width: ConversationMetrics.stepMarkColumnWidth, height: ConversationMetrics.stepMarkColumnWidth)
    }

    private var stepText: some View {
        Text(sentence)
            .font(Typography.font(.emphasis))
            .foregroundStyle(theme.agentTextFg)
            .lineLimit(step.folderRecovery == nil ? 1 : nil)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: step.folderRecovery != nil)
            .layoutPriority(1)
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
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.accent)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .disabled(sendAction == nil)
            .accessibilityLabel("Open \(offer.label) in editor")
            .accessibilityIdentifier("agent-transcript-source-\(messageID)")
            .layoutPriority(1)

            if hasResult && sendAction != nil {
                Button { toggleResult() } label: { resultChevron }
                    .buttonStyle(.plain)
                    .accessibilityLabel(collapsed ? "Expand result" : "Collapse result")
            }
            Spacer(minLength: 0)
            rowTrailing
        }
        .frame(minHeight: ConversationMetrics.toolStepMinHeight)
    }

    /// The end of the row: the retained-output reader as an icon with a tooltip, then the finished call's duration.
    @ViewBuilder
    private var rowTrailing: some View {
        if let offer = retainedOutputOffer, let sendAction, let id = UInt32(exactly: messageID), id != 0 {
            Button { sendAction(.readRetainedOutput(messageID: id, offer: offer)) } label: {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.agentSecondaryFg)
                    .padding(.horizontal, Spacing.sm)
                    .frame(height: ConversationMetrics.toolActionChipHeight)
                    .background(Capsule().fill(theme.agentTextFg.opacity(0.08)))
                    .overlay(Capsule().strokeBorder(theme.agentTextFg.opacity(0.14), lineWidth: Spacing.pixel))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Read retained output")
            .accessibilityLabel("Read retained output")
        }
        if state != .working, let duration = Self.durationLabel(durationMs) {
            Text(duration)
                .font(Typography.font(.body).monospacedDigit())
                .foregroundStyle(theme.agentMutedFg)
                .fixedSize()
                .accessibilityLabel("took \(duration)")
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
        if hasResult, let id = UInt32(exactly: messageID), id != 0 {
            sendAction?(.toggle(messageID: id))
        }
    }

    // MARK: - Expanded output

    @ViewBuilder
    private var expandedDetail: some View {
        let visiblePreviewLines = Array(previewLines.prefix(8))

        if !visiblePreviewLines.isEmpty || hasResult {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if !visiblePreviewLines.isEmpty {
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(visiblePreviewLines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(Typography.font(.body, design: .monospaced))
                                    .foregroundStyle(previewLineColor(line))
                                    .lineSpacing(ConversationMetrics.monoOutputLineSpacing)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                }

                if hasResult {
                    ViewThatFits(in: .vertical) {
                        ScrollView(.horizontal) {
                            resultContent
                        }
                        ScrollView([.horizontal, .vertical]) {
                            resultContent
                        }
                        .frame(maxHeight: ConversationMetrics.toolOutputMaxHeight)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Spacing.md)
            .padding(.horizontal, ConversationMetrics.insetCodePaddingH)
            .background(RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentCodeBg))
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
