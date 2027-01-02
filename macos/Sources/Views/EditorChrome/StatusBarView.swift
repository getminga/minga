/// The modeline: the one place Minga's state is always visible.
///
/// The bar is 32 pt tall and keeps 16 pt clear of each side of the window. The BEAM sends ordered segments with drop ranks (`Wire.StatusBarSegment`). This view measures the width it has (ADR-0001) and applies the ranks, lowest first. Mode, needs-you, the file name, change position, errors and persistent problems take precedence. If the compact forms still cannot fit, More opens the BEAM's focused inspection. Each actionable segment is a button that does what its key does, with a tooltip naming its meaning and key, and a VoiceOver label and hint. See docs/design/surfaces.md (Modeline) and docs/design/anatomy.md (Modeline segments).

import AppKit
import SwiftUI
import MingaProtocol

/// Core Animation's implicit transaction belongs to the main thread, not to one window.
final class ModelineFlush {
    static let shared = ModelineFlush()
    private var queued = false

    func request(_ flush: @escaping @MainActor () -> Void = { CATransaction.flush() }) {
        guard !queued else { return }
        queued = true
        DispatchQueue.main.async {
            // A mode change during the flush must be able to schedule its own turn.
            self.queued = false
            flush()
        }
    }
}

public struct StatusBarView: View {
    public enum Action: Equatable, Sendable {
        case executeCommand(name: String)
        case togglePanel(panel: UInt8)
        case mcpPopoverAction(offer: UInt64, actionID: String)
        case reviewBack(generation: UInt32, itemID: String)
        case reviewLatest(generation: UInt32, itemID: String)
        case reviewKeepMine(generation: UInt32, itemID: String)
        case reviewUseAgentVersion(generation: UInt32, itemID: String)
    }

    public init(
        state: StatusBarState,
        feedbackState: FeedbackState? = nil,
        mcpStatusCardState: PopoverCardState? = nil,
        onboardingVisible: Bool = false,
        sendAction: ViewActionHandler<Action>?
    ) {
        self.state = state
        self.feedbackState = feedbackState
        self.mcpStatusCardState = mcpStatusCardState
        self.onboardingVisible = onboardingVisible
        self.sendAction = sendAction
    }
    public let state: StatusBarState
    public var feedbackState: FeedbackState?
    public var mcpStatusCardState: PopoverCardState?
    public var onboardingVisible: Bool = false
    @Environment(\.themeColors) private var theme
    @State private var showFallbackMCPPopover = false

    public let sendAction: ViewActionHandler<Action>?

    /// The modeline's height, a frame metric the which-key panel anchors above.
    public static let height: CGFloat = 32

    /// The clear space between the window's side edges and the modeline's first and last items, so nothing sits in the rounded corners.
    public static let sideInset: CGFloat = Spacing.xl
    private let barHeight: CGFloat = StatusBarView.height

    public var body: some View {
        GeometryReader { proxy in
            if let review = state.review {
                reviewStatus(review, width: proxy.size.width)
            } else {
                modelineRow(width: proxy.size.width)
            }
        }
        .frame(height: barHeight)
        .anatomyPart("modeline")
        // Let SwiftUI finish updating the label before committing the pending layer changes.
        .onChange(of: state.mode) { ModelineFlush.shared.request() }
        .background(theme.roleColor(.surfaceBar))
        .focusable(false)
        .focusEffectDisabled()
    }

    // MARK: - Segments

    /// The segments the modeline keeps at `width`: the BEAM's order with its drop ranks applied, after room for the echo text and pending keys.
    public func fittedSegments(width: CGFloat) -> ModelineFit.Result {
        let available = max(0, width - 2 * Self.sideInset - pendingWidth(in: width))
        let essentialWidth = max(0, available - noticeMinimumWidth)
        let budget = max(0, available - echoWidth(in: width))
        return ModelineFit.fit(
            state.modelineLeftSegments + state.modelineRightSegments,
            leftCount: state.modelineLeftSegments.count,
            width: budget,
            essentialWidth: essentialWidth,
            gap: Spacing.md,
            measure: ModelineMetrics.width
        )
    }

    private var noticeMinimumWidth: CGFloat {
        guard !state.messageActions.isEmpty, !state.isRecordingMacro, !state.message.isEmpty else { return 0 }
        return ModelineMetrics.textWidth("Actions…") + 2 * Spacing.md
    }

    /// Returns modeline segments that overflow at `width` while onboarding owns the window,
    /// using the exact same fitting pass as `StatusBarView`.
    public static func onboardingOverflowSegments(for state: StatusBarState, width: CGFloat) -> [Wire.StatusBarSegment] {
        guard width > 0 else { return [] }
        return StatusBarView(state: state, onboardingVisible: true, sendAction: nil)
            .rowFit(width: width)
            .overflowSegments
    }

    /// The fitted row reserves the last recovery route before falling back to More.
    func rowFit(width: CGFloat) -> (segments: ModelineFit.Result, echo: CGFloat, moreTarget: String?, overflowSegments: [Wire.StatusBarSegment]) {
        let budget = max(0, width - 2 * Self.sideInset - pendingWidth(in: width))
        let essentialBudget = max(0, budget - noticeMinimumWidth)
        let full = fittedSegments(width: width)
        let moreWidth = onboardingVisible ? 0 : ModelineMetrics.textWidth("More ›") + Spacing.md
        let overflow = full.width(gap: Spacing.md, measure: ModelineMetrics.width) > essentialBudget
            || ModelineMetrics.textWidth(state.pendingKeys, monospaced: true) > width / 3
        let protected = full.left.filter { ModelineSegmentView.isProtected($0.segment) }
        let protectedWidth = protected.reduce(CGFloat(0)) { $0 + ModelineMetrics.width($1.segment, compact: $1.compact) }
            + CGFloat(max(0, protected.count - 1)) * Spacing.md
        let combined = !onboardingVisible && overflow && noticeMinimumWidth > 0 && essentialBudget - moreWidth < protectedWidth
        let fitted = overflow
            ? full.prefix(
                width: max(0, (combined ? budget : essentialBudget) - moreWidth),
                gap: Spacing.md,
                reserveRight: onboardingVisible,
                measure: ModelineMetrics.width
            )
            : full
        let available = max(0, budget - fitted.width(gap: Spacing.md, measure: ModelineMetrics.width) - (overflow ? moreWidth : 0))
        let echo = combined ? 0 : min(echoWidth(in: width), available)
        let target: String?
        let overflowSegments: [Wire.StatusBarSegment]
        if onboardingVisible {
            target = nil
            let keptIDs = Set((fitted.left + fitted.right).map(\.id))
            overflowSegments = (full.left + full.right).compactMap { keptIDs.contains($0.id) ? nil : $0.segment }
        } else {
            target = combined ? state.messageActions.first.map { "inspect_modeline_notice:" + $0.id } : overflow ? "inspect_modeline" : nil
            overflowSegments = []
        }
        return (fitted, echo, target, overflowSegments)
    }

    /// The left cluster at the leading inset, the echo text between, then pending keys and the right cluster at the trailing inset.
    func modelineRow(width: CGFloat) -> some View {
        let fit = rowFit(width: width)
        let fitted = fit.segments
        let echo = fit.echo
        let echoGap = noticeMinimumWidth > 0 && echo < noticeMinimumWidth + 2 * (Spacing.xl - Spacing.md) ? Spacing.md : Spacing.xl
        let moreLabel = "More ›"
        let hasRenderedMCP = (fitted.left + fitted.right).contains { $0.segment.kind == "mcp" }
        let mcpCard = mcpStatusCardState?.card
        let showFallbackAnchor = !hasRenderedMCP && mcpCard?.isVisible == true

        return HStack(spacing: 0) {
            cluster(fitted.left)
            if echo > 2 * echoGap {
                centerSegment(width: echo - 2 * echoGap)
                    .frame(width: echo - 2 * echoGap, alignment: .leading)
                    .padding(.horizontal, echoGap)
                    .clipped()
            }
            Spacer(minLength: 0)
            if !state.pendingKeys.isEmpty {
                showcmdBadge
                    .frame(width: pendingWidth(in: width) - Spacing.md)
                    .padding(.trailing, Spacing.md)
            }
            cluster(fitted.right)
            if showFallbackAnchor, let card = mcpCard {
                Color.clear
                    .frame(width: Spacing.pixel, height: barHeight)
                    .onAppear { showFallbackMCPPopover = true }
                    .onChange(of: mcpCard?.offer) { _, next in showFallbackMCPPopover = (next ?? 0) != 0 }
                    .popover(
                        isPresented: Binding(
                            get: { showFallbackMCPPopover && card.isVisible },
                            set: { next in
                                let wasOpen = showFallbackMCPPopover
                                showFallbackMCPPopover = next
                                if wasOpen && !next {
                                    sendAction?(.mcpPopoverAction(offer: card.offer, actionID: "dismiss"))
                                }
                            }
                        ),
                        arrowEdge: .top
                    ) {
                        MCPStatusPopoverView(card: card) { actionID in
                            showFallbackMCPPopover = false
                            sendAction?(.mcpPopoverAction(offer: card.offer, actionID: actionID))
                        }
                        .environment(\.themeColors, theme)
                        .presentationBackground(theme.roleColor(.surfaceBar))
                        .onExitCommand {
                            showFallbackMCPPopover = false
                            sendAction?(.mcpPopoverAction(offer: card.offer, actionID: "dismiss"))
                        }
                    }
            }
            if let target = fit.moreTarget {
                let title = target == "inspect_modeline" ? "Inspect modeline" : "Inspect modeline and notice"
                Button {
                    sendAction?(.executeCommand(name: target))
                } label: {
                    Text(moreLabel)
                        .font(Typography.font(ModelineMetrics.detailStep))
                        .frame(height: barHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.modelineBarFg)
                .help(target == "inspect_modeline" && !state.modelineInspectionKey.isEmpty ? "\(title) · \(state.modelineInspectionKey)" : title)
                .focusable(false)
                .accessibilityLabel(title)
                .accessibilityHint(target == "inspect_modeline" && !state.modelineInspectionKey.isEmpty ? "Press \(state.modelineInspectionKey)" : "")
                .pointingHandCursor()
                .padding(.leading, Spacing.md)
                .anatomyPart("modeline.control", text: moreLabel)
                .fixedSize()
            }
        }
        .padding(.horizontal, Self.sideInset)
        .frame(width: width, height: barHeight, alignment: .leading)
    }

    private func cluster(_ fitted: [ModelineFit.Fitted]) -> some View {
        let mcpCard = mcpStatusCardState?.card
        return HStack(spacing: Spacing.md) {
            ForEach(fitted) { kept in
                ModelineSegmentView(
                    segment: kept.segment,
                    compact: kept.compact,
                    mode: state.mode,
                    barHeight: barHeight,
                    mcpStatusCard: kept.segment.kind == "mcp" ? mcpCard : nil,
                    sendAction: sendAction
                )
                .id(kept.segment.kind == "mcp" ? AnyHashable("mcp") : AnyHashable(kept.segment)) // Keep MCP popover anchored across client count updates while preventing replaced facts from inheriting button state.
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// The indivisible steps, measured with the same faces and spacing as the buttons.
    private var noticeKeysWidth: CGFloat {
        state.messageActions.reduce(CGFloat(0)) { width, action in
            let key = action.key.isEmpty ? ModelineMetrics.textWidth(action.label) : ModelineMetrics.textWidth(action.key, weight: .medium, monospaced: true)
            let dot = ModelineMetrics.textWidth("·") + 2 * (Spacing.md - Spacing.xs)
            return width + dot + key + 2 * Spacing.xs
        }
    }

    var shortestNoticeWidth: CGFloat {
        ModelineMetrics.textWidth(state.message) + noticeKeysWidth
    }

    /// The width of the notice with each step's key and word, measured as `noticeLine` lays out its first form: the keys-only width plus, per step, the gap and the word in the small face.
    var fullNoticeWidth: CGFloat {
        state.messageActions.reduce(shortestNoticeWidth) { width, action in
            width + (action.key.isEmpty ? 0 : Spacing.xs + ModelineMetrics.textWidth(action.label))
        }
    }

    enum NoticeFit: Equatable {
        case labels, keys, details
    }

    func noticeFit(width: CGFloat) -> NoticeFit {
        if width >= fullNoticeWidth { return .labels }
        if width >= noticeKeysWidth + ModelineMetrics.textWidth("…") { return .keys }
        return .details
    }

    /// Room for the echo text: what it needs, at most a third of the bar, nothing when there is no text.
    /// A notice that names next steps is an answer, so it may take up to three quarters of the bar: room for the whole message with each step's key and word, while droppable segments give way (as in the TUI).
    /// When that does not fit, `noticeLine` falls back to the keys alone in whatever room the three quarters leave.
    func echoWidth(in width: CGFloat) -> CGFloat {
        guard hasCenterStatus else { return 0 }
        let plain = min(ModelineMetrics.textWidth(centerText) + 2 * Spacing.xl, width * 0.34)
        guard !state.messageActions.isEmpty, centerText == state.message else { return plain }
        return max(noticeMinimumWidth, plain, min(fullNoticeWidth + 2 * Spacing.xl, width * 0.75))
    }

    private func pendingWidth(in width: CGFloat) -> CGFloat {
        state.pendingKeys.isEmpty ? 0 : min(ModelineMetrics.textWidth(state.pendingKeys, monospaced: true), width / 3) + Spacing.md
    }

    private var hasCenterStatus: Bool {
        state.isRecordingMacro || !state.message.isEmpty
    }

    private var centerText: String {
        if state.isRecordingMacro, let reg = state.macroRegister { return "recording @\(String(reg))" }
        return state.message
    }

    @ViewBuilder
    private var showcmdBadge: some View {
        Text(state.pendingKeys)
            .font(Typography.font(ModelineMetrics.detailStep, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(theme.roleColor(.textMuted))
            .lineLimit(1)
            .truncationMode(.tail)
            .help("Pending keys: \(state.pendingKeys)")
            .accessibilityLabel("Pending keys \(state.pendingKeys)")
    }


    /// Protected Review chrome bypasses the bounded generic modeline groups.
    /// The compact form fits the supported 160pt minimum without hiding any action.
    private func reviewStatus(_ review: StatusBarUpdate.Review, width: CGFloat) -> some View {
        let compact = width < (review.conflictIndex != nil ? 520 : 420)
        let tight = width < 240
        return HStack(spacing: Spacing.xs) {
            if let index = review.conflictIndex {
                let current = tight ? "C\(index)" : "Conflict \(index)"
                let stale = tight ? "S\(index)" : "Stale conflict \(index)"
                ZStack(alignment: .leading) {
                    Text(stale).hidden()
                    Text(review.freshness == .stale ? stale : current)
                }
                .font(Typography.font(ModelineMetrics.detailStep))
                .lineLimit(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(review.freshness == .stale ? "Stale conflict \(index)" : "Conflict \(index) selected")
            } else {
                ReviewFreshnessLabel(freshness: review.freshness, compact: compact)
            }
            ReviewButtons(review: review, compact: compact, sendAction: sendAction, tight: tight)
            if width >= 560 {
                Text(review.path)
                    .font(Typography.font(ModelineMetrics.detailStep))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.sideInset)
        .padding(.leading, review.conflictIndex != nil ? Spacing.md : 0)
        .foregroundStyle(theme.modelineBarFg)
        .frame(width: width, height: barHeight, alignment: .leading)
    }

    /// Reserves the same intrinsic width when a background write changes freshness.
    public struct ReviewFreshnessLabel: View {
        public let freshness: StatusBarUpdate.Review.Freshness
        public let compact: Bool

        public init(freshness: StatusBarUpdate.Review.Freshness, compact: Bool) {
            self.freshness = freshness
            self.compact = compact
        }

        public var body: some View {
            ZStack(alignment: .leading) {
                Text(compact ? "RO · Current" : "Read-only · Current").hidden()
                Text(compact
                     ? (freshness == .stale ? "RO · Stale" : "RO · Current")
                     : (freshness == .stale ? "Read-only · Stale" : "Read-only · Current"))
            }
            .font(Typography.font(ModelineMetrics.detailStep))
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(freshness == .stale ? "Read-only Review, stale" : "Read-only Review, current")
        }
    }

    /// Each rendered Button closes over this value snapshot, never mutable selection.
    public struct ReviewButtons: View {
        public let review: StatusBarUpdate.Review
        public let compact: Bool
        public let sendAction: ViewActionHandler<Action>?
        private let tight: Bool

        public init(review: StatusBarUpdate.Review, compact: Bool, sendAction: ViewActionHandler<Action>?, tight: Bool = false) {
            self.review = review
            self.compact = compact
            self.sendAction = sendAction
            self.tight = tight
        }

        public var body: some View {
            HStack(spacing: 0) {
                reviewButton("Back to chat", symbol: "arrow.uturn.backward", accessibility: "Back to chat") {
                    sendAction?(.reviewBack(generation: review.generation, itemID: review.itemID))
                }
                reviewButton("Review latest", symbol: "arrow.clockwise", accessibility: "Review latest changes in \(review.path)") {
                    sendAction?(.reviewLatest(generation: review.generation, itemID: review.itemID))
                }
                .disabled(review.freshness != .stale || sendAction == nil)
                .opacity(review.freshness == .stale ? 1 : 0.4)
                reviewButton("Help", symbol: "questionmark.circle", accessibility: "Agent help") {
                    sendAction?(.executeCommand(name: "agent_toggle_help"))
                }
            }
            .fixedSize()
        }

        private func reviewButton(_ title: String, symbol: String?, accessibility: String, key: String? = nil, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Group {
                    // A one-character key (Vim) stands in for the title; a chord does not fit.
                    if tight, let key, key.count == 1 {
                        Text(key)
                            .frame(width: 24, height: 24)
                    } else if compact, let symbol {
                        Image(systemName: symbol)
                            .frame(width: 24, height: 24)
                    } else {
                        Text(title)
                            .padding(.horizontal, compact ? Spacing.xs : Spacing.sm)
                            .frame(height: 24)
                    }
                }
                .font(Typography.font(ModelineMetrics.detailStep))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sendAction == nil)
            .focusable(false)
            .accessibilityLabel(accessibility)
            .help(accessibility)
        }
    }

    // MARK: - Notice actions

    /// Each button names the actual notice offer, not its position in the latest list.
    @ViewBuilder
    private func noticeActions(words: Bool) -> some View {
        ForEach(state.messageActions, id: \.id) { action in
            Text("·")
                .font(Typography.font(ModelineMetrics.detailStep))
                .foregroundStyle(theme.roleColor(.textMuted))
                .padding(.horizontal, Spacing.md - Spacing.xs)
            Button {
                sendAction?(.executeCommand(name: action.id))
            } label: {
                HStack(spacing: Spacing.xs) {
                    if !action.key.isEmpty {
                        Text(action.key)
                            .font(Typography.font(ModelineMetrics.detailStep, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.roleColor(.focus))
                    }
                    if words || action.key.isEmpty {
                        Text(action.label)
                            .font(Typography.font(ModelineMetrics.detailStep))
                            .foregroundStyle(theme.modelineBarFg)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .anatomyPart("notice.action", text: action.key.isEmpty ? action.label : words ? "\(action.key) \(action.label)" : action.key, font: ModelineMetrics.detailStep)
            .accessibilityLabel(Text(action.key.isEmpty ? action.label : "\(action.label), \(action.key)"))
            .help(action.key.isEmpty ? action.label : "\(action.label) · \(action.key)")
        }
    }

    /// A notice that names next steps is an answer, so its message reads in the chrome text colour, and only the dots between steps are muted (docs/design/anatomy.md, "Notice"); the TUI draws it the same way. Other echo text stays secondary.
    static func messageOpacity(namesNextSteps: Bool) -> Double {
        namesNextSteps ? 1 : 0.9
    }

    /// Shortens verbose `"Restored N files from last time..."` notices when space is tight so the outcome count stays visible before any middle truncation.
    static func displayNoticeMessage(_ message: String, availableWidth: CGFloat) -> String {
        guard message.hasPrefix("Restored "),
              ModelineMetrics.textWidth(message) > availableWidth else {
            return message
        }
        let withoutQualifier = message.components(separatedBy: " · ").first ?? message
        if ModelineMetrics.textWidth(withoutQualifier) <= availableWidth {
            return withoutQualifier
        }
        if let range = withoutQualifier.range(of: " from last time") {
            let short = String(withoutQualifier[..<range.lowerBound])
            return short
        }
        return withoutQualifier
    }

    /// Full labels first, then intact keys, then a bounded route to the complete notice.
    @ViewBuilder
    private func noticeLine(width: CGFloat) -> some View {
        let isRestored = state.message.hasPrefix("Restored ")
        let displayText = Self.displayNoticeMessage(state.message, availableWidth: width)
        let message = Text(displayText)
            .font(Typography.font(ModelineMetrics.detailStep))
            .foregroundStyle(theme.modelineBarFg.opacity(Self.messageOpacity(namesNextSteps: !state.messageActions.isEmpty)))
            .lineLimit(1)
            .truncationMode((state.messageActions.isEmpty || isRestored) ? .tail : .middle)
            .anatomyPart("notice.message", text: state.message, font: ModelineMetrics.detailStep)
        if let first = state.messageActions.first {
            let details = "notice_details:" + first.id
            let fit = noticeFit(width: width)
            if fit != .details {
                HStack(spacing: Spacing.xs) {
                    Button {
                        sendAction?(.executeCommand(name: details))
                    } label: {
                        message
                    }
                    .buttonStyle(.plain)
                    .id(details)
                    .help("Inspect notice and next steps: \(state.message)")
                    .accessibilityLabel(state.message)
                    .accessibilityHint("Inspect notice and next steps")
                    noticeActions(words: fit == .labels)
                }
            } else {
                Button {
                    sendAction?(.executeCommand(name: details))
                } label: {
                    HStack(spacing: Spacing.xs) {
                        if width >= ModelineMetrics.textWidth("Actions…") + Spacing.xs + ModelineMetrics.textWidth("…") {
                            message
                        }
                        Text("Actions…")
                            .font(Typography.font(ModelineMetrics.detailStep))
                            .foregroundStyle(theme.roleColor(.focus))
                            .fixedSize()
                    }
                }
                .buttonStyle(.plain)
                .id(details)
                .help("Inspect notice and next steps: \(state.message)")
                .accessibilityLabel("Inspect notice and next steps: \(state.message)")
            }
        } else {
            message
        }
    }

    // MARK: - Center segment (transient indicators)

    @ViewBuilder
    private func centerSegment(width: CGFloat) -> some View {
        if state.isRecordingMacro, let reg = state.macroRegister {
            HStack(spacing: Spacing.xs) {
                Circle()
                    .fill(theme.roleColor(.you))
                    .frame(width: Spacing.sm, height: Spacing.sm)
                Text("recording @\(String(reg))")
                    .font(Typography.font(ModelineMetrics.detailStep))
                    .foregroundStyle(theme.roleColor(.textMuted))
            }
        } else if !state.message.isEmpty {
            HStack(spacing: Spacing.xs) {
                if state.messageActions.isEmpty, feedbackState?.showingSpinner == true, FeedbackState.isInflight(state.message) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 14, height: 14)
                        .transition(.opacity)
                }
                noticeLine(width: width)
            }
        }
    }
}

public enum StatusBarModelineFont {
    public static func containsPrivateUseGlyph(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            isPrivateUseScalar(scalar.value)
        }
    }

    private static func isPrivateUseScalar(_ value: UInt32) -> Bool {
        (value >= 0xE000 && value <= 0xF8FF) ||
            (value >= 0xF0000 && value <= 0xFFFFD) ||
            (value >= 0x100000 && value <= 0x10FFFD)
    }
}

// MARK: - Previews

private func statusBarPreviewState(mode: PreviewFixtures.PreviewMode = .normal) -> StatusBarState {
    let state = StatusBarState()
    state.update(from: PreviewFixtures.statusBarUpdate(agentVisible: false, mode: mode))
    return state
}

private func statusBarAgentPreviewState() -> StatusBarState {
    let state = StatusBarState()
    state.update(from: PreviewFixtures.statusBarUpdate(agentVisible: true, mode: .normal))
    return state
}

#Preview("Status Bar – Normal", traits: .mingaChrome) {
    StatusBarView(state: statusBarPreviewState(mode: .normal), sendAction: { _ in })
        .frame(width: 800, height: 28)
}

#Preview("Status Bar – Insert", traits: .mingaChrome) {
    StatusBarView(state: statusBarPreviewState(mode: .insert), sendAction: { _ in })
        .frame(width: 800, height: 28)
}

#Preview("Status Bar – Agent Running", traits: .mingaChrome) {
    StatusBarView(state: statusBarAgentPreviewState(), sendAction: { _ in })
        .frame(width: 800, height: 28)
}
