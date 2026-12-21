import SwiftUI
import MingaProtocol

/// The card that asks to approve one tool call. The BEAM authors everything on it: the question, the preview, what the call needs (`offer.accessLines`) and the controls (`offer.actions`). The card draws them as sent and never decides which controls exist; keys typed while it has focus go to the BEAM, which resolves them against the same offer.
/// While the composer has focus the keys type into the draft instead; the BEAM then sends `offer.keyHint`, and the card draws its controls without their keys and says how to leave the composer.
public struct AgentApprovalCard: View {
    public enum Action: Equatable, Sendable {
        /// A control on the card was clicked: send its BEAM-authored decision for the displayed approval.
        case decide(sessionId: String, requestId: String, toolCallId: String, decision: AgentApprovalDecision)
        case openActMenu(sessionId: String, requestId: String, toolCallId: String)
    }

    public init(name: String, summary: String, toolCallId: String, sessionId: String, requestId: String, previewKind: UInt8, previewLines: [String], offer: Wire.ApprovalOffer, sendAction: ViewActionHandler<Action>?) {
        self.name = name
        self.summary = summary
        self.sessionId = sessionId
        self.requestId = requestId
        self.toolCallId = toolCallId
        self.previewKind = previewKind
        self.previewLines = previewLines
        self.offer = offer
        self.sendAction = sendAction
    }
    public let name: String
    public let summary: String
    public let sessionId: String
    public let requestId: String
    public let toolCallId: String
    public let previewKind: UInt8
    public let previewLines: [String]
    public let offer: Wire.ApprovalOffer
    @Environment(\.themeColors) private var theme
    public let sendAction: ViewActionHandler<Action>?

    public var body: some View {
        let visiblePreviewLines = Array(previewLines.prefix(8))

        VStack(alignment: .leading, spacing: ConversationMetrics.approvalSectionGap) {
            approvalToolCallHeader

            if !visiblePreviewLines.isEmpty {
                approvalPreviewLines(visiblePreviewLines)
            }

            if !offer.accessLines.isEmpty {
                approvalAccessLines(offer.accessLines)
            }

            if !offer.actions.isEmpty {
                approvalButtons
                    .padding(.top, Spacing.hairline)
            }

            if let keyHint = offer.keyHint {
                approvalKeyHint(keyHint)
            }
        }
        .padding(Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(approvalCardBackground)
        .overlay(approvalCardBorder)
    }

    // MARK: - Header

    @ViewBuilder
    private var approvalToolCallHeader: some View {
        if offer.filename != nil || offer.diffCounts != nil {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xl) {
                    approvalQuestion
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    approvalEditMetadata
                        .fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    approvalQuestion
                    approvalEditMetadata
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        } else {
            approvalQuestion
        }
    }

    /// The BEAM's question stays intact when metadata no longer fits on the same line.
    private var approvalQuestion: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            Image(systemName: "exclamationmark.shield")
                .font(Typography.font(.emphasis))
                .foregroundStyle(isFocused ? theme.roleColor(.needsYou) : theme.agentMutedFg)
                .accessibilityHidden(true)

            Text(summary)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.agentTextFg)
                .lineLimit(2)
                .anatomyPart("conversation.approvalQuestion", text: summary, font: .emphasis)
        }
    }

    private var approvalEditMetadata: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
            if let filename = offer.filename {
                Text(filename)
                    .font(Typography.font(.body, design: .monospaced))
                    .foregroundStyle(theme.agentSecondaryFg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(filename)
            }
            if let counts = offer.diffCounts {
                AgentLineDiffCountLabel(counts: counts)
            }
        }
        .anatomyPart("conversation.approvalChange")
    }

    // MARK: - Preview lines

    private func approvalPreviewLines(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                approvalPreviewLine(line)
            }
        }
        .padding(.vertical, Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(approvalPreviewBackground)
        .clipShape(RoundedRectangle(cornerRadius: Radius.md))
    }

    /// A preview line wraps to the card and is never cut: a command is the decision itself, and a part of it that is not drawn is a part approved unread.
    /// A diff is shaded across the card's width, added lines in the done role and removed lines in the failure role, so the change reads at a glance.
    private func approvalPreviewLine(_ line: String) -> some View {
        let role = Self.diffRole(line)
        return Text(line)
            .font(Typography.font(.body, design: .monospaced))
            .foregroundStyle(role.map { theme.roleColor($0) } ?? theme.agentTextFg.opacity(0.85))
            .lineSpacing(ConversationMetrics.approvalDiffLineSpacing)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, ConversationMetrics.insetCodePaddingH)
            .padding(.vertical, ConversationMetrics.approvalDiffRowPaddingV)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(role.map { theme.roleColor($0).opacity(Self.diffShade) } ?? Color.clear)
    }

    /// How strongly an added or removed line's role shades its row.
    static let diffShade = 0.14
    /// Subtle needs-you fill tint for the approval card.
    static let cardTint = 0.10
    static let cardBorderOpacity = 0.75

    /// The colour role of a diff line: added, removed, or neither (context and file headers).
    static func diffRole(_ line: String) -> ColorRole? {
        if line.hasPrefix("+++") || line.hasPrefix("---") { return nil }
        if line.hasPrefix("+") { return .done }
        if line.hasPrefix("-") { return .failure }
        return nil
    }

    // MARK: - Access lines

    /// What the call needs beyond the sandbox's defaults, and why, as the BEAM wrote it. Each line wraps and is never cut: it is part of what is approved.
    private func approvalAccessLines(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.hairline) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.agentTextFg)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Buttons

    private var approvalButtons: some View {
        // Deny is set apart from the ways to allow: at the trailing edge of a wide card, after a larger gap in a narrow one.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.md) {
                approvalButtonContent(allowing)
                if !denying.isEmpty {
                    Spacer(minLength: Spacing.xl)
                    approvalButtonContent(denying)
                }
            }
            VStack(alignment: .leading, spacing: Spacing.sm) {
                approvalButtonContent(allowing)
                if !denying.isEmpty {
                    approvalButtonContent(denying)
                        .padding(.top, Spacing.sm)
                }
            }
        }
        .contentShape(Rectangle())
        .overlay {
            SecondaryClick {
                sendAction?(.openActMenu(sessionId: sessionId, requestId: requestId, toolCallId: toolCallId))
            }
            .accessibilityHidden(true)
        }
        .accessibilityAction(named: Text("Show Approval Actions")) {
            sendAction?(.openActMenu(sessionId: sessionId, requestId: requestId, toolCallId: toolCallId))
        }
    }

    /// The offer's controls in the BEAM's order with their place on the card: the first is the primary control (`Allow once`).
    private var indexedActions: [(index: Int, action: Wire.ApprovalAction)] {
        offer.actions.enumerated().map { (index: $0.offset, action: $0.element) }
    }

    private var allowing: [(index: Int, action: Wire.ApprovalAction)] { indexedActions.filter { $0.action.decision != .reject } }
    private var denying: [(index: Int, action: Wire.ApprovalAction)] { indexedActions.filter { $0.action.decision == .reject } }

    /// Each control sends its own decision, drawn as `[key] label` while its key answers the card and as its label alone
    /// while the composer holds the keys.
    @ViewBuilder
    private func approvalButtonContent(_ actions: [(index: Int, action: Wire.ApprovalAction)]) -> some View {
        ForEach(actions, id: \.index) { entry in
            approvalButton(entry.action, prominent: entry.index == 0)
        }
    }

    @ViewBuilder
    private func approvalButton(_ action: Wire.ApprovalAction, prominent: Bool) -> some View {
        // A String title is drawn verbatim; a literal would be read as a localized, Markdown-styled key and restyle the BEAM's backticks.
        let accessibleTitle: String = offer.keyHint == nil ? "[\(action.key)] \(action.label)" : action.label
        Button {
            sendAction?(.decide(sessionId: sessionId, requestId: requestId, toolCallId: toolCallId, decision: action.decision))
        } label: {
            HStack(spacing: ConversationMetrics.pillContentGap) {
                if prominent {
                    Image(systemName: "checkmark")
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .accessibilityHidden(true)
                } else if action.decision == .reject {
                    Image(systemName: "xmark")
                        .font(Typography.font(.body, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.failure))
                        .accessibilityHidden(true)
                }
                Text(action.label)
                    .font(Typography.font(.body, weight: prominent ? .medium : .regular))
                    .lineLimit(1)
                    .allowsTightening(true)
                    .minimumScaleFactor(0.92)
                if offer.keyHint == nil {
                    Text(action.key)
                        .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                        .foregroundStyle(prominent ? theme.editorBg.opacity(0.75) : theme.accent)
                }
            }
            .foregroundStyle(prominent ? theme.editorBg : theme.agentTextFg)
            .padding(.horizontal, ConversationMetrics.pillPaddingH)
            .frame(minHeight: ConversationMetrics.pillHeight)
            .background(Capsule().fill(prominent ? theme.accent : theme.agentTextFg.opacity(0.12)))
            .overlay(
                Capsule().strokeBorder(
                    prominent ? Color.clear : theme.agentTextFg.opacity(0.16),
                    lineWidth: Spacing.pixel
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibleTitle)
    }

    // MARK: - Key hint

    /// How to reach the card's keys from the composer, split into individual keycap pills so repeated tokens like "esc esc" read clearly instead of as a typo.
    private func approvalKeyHint(_ hint: AgentComposerHint) -> some View {
        let keyTokens = hint.keys.split(whereSeparator: \.isWhitespace).map(String.init)
        let keycapShape = RoundedRectangle(cornerRadius: Radius.sm)
        let keycapFillOpacity = theme.isLightSurface
            ? ConversationMetrics.userCardFillOpacityLight
            : ConversationMetrics.userCardFillOpacity
        let keycapBorderOpacity = theme.isLightSurface
            ? ConversationMetrics.userCardBorderOpacityLight
            : ConversationMetrics.userCardBorderOpacity

        return HStack(spacing: Spacing.sm) {
            HStack(spacing: Spacing.xs) {
                ForEach(Array(keyTokens.enumerated()), id: \.offset) { _, token in
                    Text(token)
                        .font(Typography.font(.small, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.agentTextFg)
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.hairline)
                        .background(keycapShape.fill(theme.roleColor(.surfaceRaised).opacity(keycapFillOpacity)))
                        .overlay(
                            keycapShape.strokeBorder(
                                theme.roleColor(.border).opacity(keycapBorderOpacity),
                                lineWidth: Spacing.pixel
                            )
                        )
                }
            }
            Text(hint.action)
                .font(Typography.font(.body))
                .foregroundStyle(theme.agentMutedFg)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(hint.keys) \(hint.action)")
    }

    // MARK: - Card chrome

    private var isFocused: Bool { offer.keyHint == nil }

    private var approvalCardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius)
        let fillOpacity = theme.isLightSurface ? ConversationMetrics.userCardFillOpacityLight : ConversationMetrics.userCardFillOpacity
        return shape
            .fill(theme.roleColor(.surfaceRaised).opacity(fillOpacity))
            .overlay {
                if isFocused {
                    shape.fill(theme.roleColor(.needsYou).opacity(ConversationMetrics.approvalFocusedTintOpacity))
                }
            }
            .overlay(alignment: .leading) {
                if isFocused {
                    Rectangle()
                        .fill(theme.roleColor(.needsYou))
                        .frame(width: ConversationMetrics.approvalEdgeWidth)
                }
            }
            .clipShape(shape)
    }

    private var approvalCardBorder: some View {
        let unfocusedBorderOpacity = theme.isLightSurface
            ? ConversationMetrics.userCardBorderOpacityLight
            : ConversationMetrics.approvalUnfocusedBorderOpacity
        return RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius)
            .strokeBorder(
                isFocused
                    ? theme.roleColor(.needsYou).opacity(Self.cardBorderOpacity)
                    : theme.roleColor(.border).opacity(unfocusedBorderOpacity),
                lineWidth: Spacing.pixel
            )
    }

    private var approvalPreviewBackground: some View {
        RoundedRectangle(cornerRadius: Radius.md).fill(theme.agentCodeBg)
    }

    private func approvalPreviewLabel(_ kind: UInt8) -> String {
        switch kind {
        case 1: return "Diff"
        case 2: return "Command"
        case 3: return "Target"
        default: return "Args"
        }
    }
}
