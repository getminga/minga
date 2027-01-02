/// Modeline segments: how the macOS modeline fits the BEAM's segments to its width and draws each one.

import AppKit
import SwiftUI
import MingaProtocol

/// Fits the BEAM's modeline segments to a width by applying their drop ranks.
///
/// Ranks apply in ascending order until the segments, one gap apart within each cluster and one gap between the clusters, fit. Every segment at the current rank goes at once; a segment with a compact form collapses to its state mark and compact text instead, and stays. Rank 0 never drops. The Go TUI applies the same rule (`fitModeline` in `render_chrome.go`).
public enum ModelineFit {
    /// One segment the modeline keeps: its index in the BEAM's order, and whether it shows its compact form.
    public struct Fitted: Identifiable, Equatable {
        public let id: Int
        public let segment: Wire.StatusBarSegment
        public let compact: Bool
    }

    /// The kept segments, split back into the left and right clusters.
    public struct Result: Equatable {
        public let left: [Fitted]
        public let right: [Fitted]

        /// Every kept segment's kind, left to right.
        public var kinds: [String] { (left + right).map(\.segment.kind) }

        func width(gap: CGFloat, measure: (Wire.StatusBarSegment, Bool) -> CGFloat) -> CGFloat {
            let kept = left + right
            return kept.reduce(0) { $0 + measure($1.segment, $1.compact) } + CGFloat(max(0, kept.count - 1)) * gap
        }

        // Show only whole chips before More, reserving protected chips (mode and needs_you) even when filename precedes needs_you.
        func prefix(
            width: CGFloat,
            gap: CGFloat,
            reserveRight: Bool = false,
            measure: (Wire.StatusBarSegment, Bool) -> CGFloat
        ) -> Result {
            let all = left + right
            var keptIndices: Set<Int> = []
            var used: CGFloat = 0
            var allProtectedFit = true

            for (index, item) in left.enumerated() where ModelineSegmentView.isProtected(item.segment) {
                let size = measure(item.segment, item.compact) + (keptIndices.isEmpty ? 0 : gap)
                if used + size > width {
                    allProtectedFit = false
                    break
                }
                used += size
                keptIndices.insert(index)
            }

            if reserveRight && allProtectedFit {
                for (offset, item) in right.enumerated() {
                    let index = left.count + offset
                    let size = measure(item.segment, item.compact) + (keptIndices.isEmpty ? 0 : gap)
                    if used + size > width { break }
                    used += size
                    keptIndices.insert(index)
                }
            }

            if allProtectedFit {
                for (index, item) in all.enumerated() where !keptIndices.contains(index) {
                    let size = measure(item.segment, item.compact) + (keptIndices.isEmpty ? 0 : gap)
                    if used + size > width { break }
                    used += size
                    keptIndices.insert(index)
                }
            }

            let keptLeft = left.enumerated().compactMap { keptIndices.contains($0.offset) ? $0.element : nil }
            let keptRight = right.enumerated().compactMap { keptIndices.contains(left.count + $0.offset) ? $0.element : nil }
            return Result(left: keptLeft, right: keptRight)
        }
    }

    /// Applies drop ranks to `segments` (the left cluster's `leftCount` segments, then the right cluster's) until they fit in `width`.
    public static func fit(
        _ segments: [Wire.StatusBarSegment],
        leftCount: Int,
        width: CGFloat,
        essentialWidth: CGFloat? = nil,
        gap: CGFloat,
        measure: (Wire.StatusBarSegment, Bool) -> CGFloat
    ) -> Result {
        var compact = Array(repeating: false, count: segments.count)
        var dropped = Array(repeating: false, count: segments.count)

        func total() -> CGFloat {
            var sum: CGFloat = 0
            var counts = (left: 0, right: 0)
            for (index, segment) in segments.enumerated() where !dropped[index] {
                sum += measure(segment, compact[index])
                if index < leftCount { counts.left += 1 } else { counts.right += 1 }
            }
            sum += CGFloat(max(counts.left - 1, 0) + max(counts.right - 1, 0)) * gap
            if counts.left > 0 && counts.right > 0 { sum += gap }
            return sum
        }

        let ranks = Set(segments.map(\.drop).filter { $0 > 0 }).sorted()
        for rank in ranks where total() > width {
            for (index, segment) in segments.enumerated() where segment.drop == rank {
                if segment.compact != nil {
                    compact[index] = true
                } else {
                    dropped[index] = true
                }
            }
        }
        if total() > (essentialWidth ?? width) {
            for (index, segment) in segments.enumerated() where segment.drop == 0 && segment.compact != nil {
                compact[index] = true
            }
        }

        var left: [Fitted] = []
        var right: [Fitted] = []
        for (index, segment) in segments.enumerated() where !dropped[index] {
            let kept = Fitted(id: index, segment: segment, compact: compact[index])
            if index < leftCount { left.append(kept) } else { right.append(kept) }
        }
        return Result(left: left, right: right)
    }
}

/// Text and mark widths of modeline segments, measured with the fonts `ModelineSegmentView` draws them in.
///
/// The modeline sets the item that names where you are (the file name, and needs-you) in the `emphasis` step, 13 pt semibold, and everything else, including the file's folder, in the `body` step, 12 pt (docs/design/anatomy.md, "Modeline segments").
public enum ModelineMetrics {
    /// The step of the modeline's primary text: the file name and needs-you.
    public static let primaryStep: Typography.Step = .emphasis
    /// The step of every other modeline word: other items, the folder, the echo text and controls.
    public static let detailStep: Typography.Step = .body

    /// True for the items set as primary text (only the focused surface name: filename or conversation title).
    public static func isPrimary(_ segment: Wire.StatusBarSegment) -> Bool {
        segment.kind == "filename"
    }

    /// The step a segment's words are set in, and whether they are semibold.
    static func face(_ segment: Wire.StatusBarSegment) -> (step: Typography.Step, semibold: Bool) {
        if isPrimary(segment) { return (primaryStep, true) }
        return (detailStep, segment.isBold || ModelineSegmentView.isMCPControl(segment))
    }

    /// The width of one segment as `ModelineSegmentView` draws it, in its full or compact form: its mark or icon, its words, and its detail.
    public static func width(_ segment: Wire.StatusBarSegment, compact: Bool) -> CGFloat {
        if segment.kind == "mode" {
            return textWidth(segment.text, weight: .semibold) + 2 * Spacing.sm
        }
        if ModelineSegmentView.isCompactMCPIcon(segment) {
            return MCPPopoverMetrics.iconHitWidth
        }
        let rawWords = compact ? (segment.compact ?? "") : segment.text
        let (words, isUnsaved) = ModelineSegmentView.splitUnsavedMarker(rawWords, kind: segment.kind)
        let (step, semibold) = face(segment)
        let mark = ModelineSegmentView.hasMark(segment) ? ModelineSegmentView.markSize + (words.isEmpty ? 0 : Spacing.sm) : 0
        let dot = isUnsaved ? Spacing.sm + PaneHeaderMetrics.modifiedDotSize : 0
        let detail = compact || segment.detail.isEmpty ? 0 : Spacing.sm + textWidth(segment.detail)
        return mark + textWidth(words, step: step, weight: semibold ? .semibold : .regular) + dot + detail
    }

    /// The width of `text` set in `step`, by default the modeline's detail step.
    public static func textWidth(_ text: String, step: Typography.Step = detailStep, weight: NSFont.Weight = .regular, monospaced: Bool = false) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let size = step.rawValue
        let font = monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}

private struct StoryboardOpenPopoverKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    package var storyboardOpenPopover: String? {
        get { self[StoryboardOpenPopoverKey.self] }
        set { self[StoryboardOpenPopoverKey.self] = newValue }
    }
}

/// One modeline segment: the mode pill, or an icon (a state's mark, or the picture for the BEAM's icon name) before the words and the dimmer detail.
///
/// A segment with a command is a button that runs it, the same command its key runs. The tooltip names what the segment means and its key ("1 task needs you · SPC a a"); VoiceOver reads the meaning as the label and the key as the hint.
struct ModelineSegmentView: View {
    let segment: Wire.StatusBarSegment
    let compact: Bool
    let mode: EditorMode
    let barHeight: CGFloat
    var mcpStatusCard: Wire.PopoverCard? = nil
    let sendAction: ViewActionHandler<StatusBarView.Action>?

    @Environment(\.themeColors) private var theme
    @Environment(\.storyboardOpenPopover) private var storyboardOpenPopover
    @State private var isHovered = false
    @State private var showMCPPopover = false

    /// The side of the box a state mark or icon sits in.
    static let markSize: CGFloat = Typography.Step.body.rawValue

    /// The side of a state's mark inside that box.
    static let stateMarkSize: CGFloat = Typography.Step.caption.rawValue

    /// True for the normal connected MCP indicator (`:mcp_server` on, `:mcp_commands` off).
    static func isCompactMCPIcon(_ segment: Wire.StatusBarSegment) -> Bool {
        segment.kind == "mcp" && segment.drop != 0
    }

    /// True for active external command control (`:mcp_server` and `:mcp_commands` both on).
    static func isMCPControl(_ segment: Wire.StatusBarSegment) -> Bool {
        segment.kind == "mcp" && segment.drop == 0
    }

    /// True for segments protected inside `ModelineFit.Result.prefix`.
    static func isProtected(_ segment: Wire.StatusBarSegment) -> Bool {
        segment.kind == "mode" || segment.kind == "needs_you" || isMCPControl(segment)
    }

    /// True when the segment draws a mark or an icon before its words.
    static func hasMark(_ segment: Wire.StatusBarSegment) -> Bool {
        segment.state != nil || symbol(for: segment.icon, drop: segment.drop, kind: segment.kind) != nil
    }

    /// True for quiet metadata segments whose label text uses `text_muted`.
    static func isQuietMetadata(_ segment: Wire.StatusBarSegment) -> Bool {
        switch segment.kind {
        case "git", "filetype", "position", "installing": return true
        default: return false
        }
    }

    /// True for built-in chrome/semantic segments whose label text stays neutral `text` while only their mark or icon carries semantic colour.
    static func isNeutralLabelSegment(_ segment: Wire.StatusBarSegment) -> Bool {
        if segment.state != nil { return true }
        switch segment.kind {
        case "filename", "result_list_hint", "change", "needs_you", "minga",
             "minga_failed", "minga_waiting", "errors", "warnings", "problem",
             "notices", "lsp", "parser", "plan_limit", "mcp", "background_agent",
             "percent", "indent", "merge_conflict":
            return true
        default:
            return false
        }
    }

    /// The SF Symbol for each icon name the BEAM sends (docs/GUI_PROTOCOL.md, `ModelineSegments`); nil for none or a name this build does not know.
    static func symbol(for icon: String, drop: UInt8 = 0, kind: String = "") -> String? {
        switch icon {
        case "file": return "doc"
        case "minga": return "sparkles"
        case "minga_edit": return "pencil.line"
        case "branch": return "arrow.triangle.branch"
        case "error": return "xmark.circle.fill"
        case "warning": return "exclamationmark.triangle.fill"
        case "problem": return "exclamationmark.octagon.fill"
        case "notices": return drop == 0 ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill"
        case "filetype": return "chevron.left.forwardslash.chevron.right"
        case "mcp": return kind == "mcp" && drop == 0 ? "powerplug.fill" : "powerplug"
        case "background_agents": return "square.stack"
        case "plan_limit": return "gauge.with.dots.needle.67percent"
        case "scroll": return "arrow.up.and.down.text.horizontal"
        case "indent": return "increase.indent"
        case "merge_conflict": return "arrow.triangle.merge"
        case "results": return "list.bullet"
        case "package": return "shippingbox"
        default: return nil
        }
    }

    @ViewBuilder
    var body: some View {
        if segment.kind == "mcp" {
            segmentBase
                .onAppear {
                    showMCPPopover = mcpStatusCard?.isVisible == true || storyboardOpenPopover == "mcp_status"
                }
                .onChange(of: mcpStatusCard?.offer) { _, _ in
                    showMCPPopover = mcpStatusCard?.isVisible == true || storyboardOpenPopover == "mcp_status"
                }
                .onChange(of: storyboardOpenPopover) { _, target in
                    if target == "mcp_status" { showMCPPopover = true }
                }
                .popover(isPresented: mcpPopoverPresentedBinding, arrowEdge: .top) {
                    if let card = mcpStatusCard, card.isVisible {
                        MCPStatusPopoverView(card: card) { actionID in
                            showMCPPopover = false
                            sendAction?(.mcpPopoverAction(offer: card.offer, actionID: actionID))
                        }
                        .environment(\.themeColors, theme)
                        .presentationBackground(theme.roleColor(.surfaceBar))
                        .onExitCommand {
                            showMCPPopover = false
                            sendAction?(.mcpPopoverAction(offer: card.offer, actionID: "dismiss"))
                        }
                    }
                }
        } else {
            segmentBase
        }
    }

    @ViewBuilder
    private var segmentBase: some View {
        if segment.command.isEmpty {
            content
                .help(tooltip)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
        } else if segment.kind == "mode" {
            Button(action: { sendAction?(.executeCommand(name: segment.command)) }) {
                content
            }
            .buttonStyle(.plain)
            .help(tooltip)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(segment.key.isEmpty ? "" : "Press \(segment.key)")
            .pointingHandCursor()
        } else {
            Button(action: { sendAction?(.executeCommand(name: segment.command)) }) {
                content
            }
            .buttonStyle(ModelineSegmentButtonStyle(textColor: theme.roleColor(.text), isHovered: isHovered))
            .onHover { isHovered = $0 }
            .help(tooltip)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(segment.key.isEmpty ? "" : "Press \(segment.key)")
            .accessibilityIdentifier(segment.kind == "mcp" ? "modeline-mcp-button" : "")
            .pointingHandCursor()
        }
    }

    private var mcpPopoverPresentedBinding: Binding<Bool> {
        Binding(
            get: { showMCPPopover && (mcpStatusCard?.isVisible == true) },
            set: { next in
                let wasOpen = showMCPPopover
                showMCPPopover = next
                if wasOpen && !next, let card = mcpStatusCard, card.isVisible {
                    sendAction?(.mcpPopoverAction(offer: card.offer, actionID: "dismiss"))
                }
            }
        )
    }

    /// Splits the trailing `" ●"` dirty indicator from a filename segment so it renders as a crisp 5 pt dot.
    static func splitUnsavedMarker(_ text: String, kind: String) -> (name: String, unsaved: Bool) {
        if kind == "filename", text.hasSuffix(" ●") {
            return (String(text.dropLast(2)), true)
        }
        return (text, false)
    }

    @ViewBuilder
    private var content: some View {
        Group {
            if segment.kind == "mode" {
                modePill
            } else if Self.isCompactMCPIcon(segment) {
                mark
                    .frame(width: MCPPopoverMetrics.iconHitWidth, height: barHeight)
            } else {
                let (step, semibold) = ModelineMetrics.face(segment)
                let (displayName, isUnsaved) = Self.splitUnsavedMarker(words, kind: segment.kind)
                HStack(spacing: Spacing.sm) {
                    mark
                    if !displayName.isEmpty {
                        Text(displayName)
                            .font(Typography.font(step, weight: semibold ? .semibold : .regular))
                            .foregroundStyle(labelForeground)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if isUnsaved {
                        Circle()
                            .fill(labelForeground)
                            .frame(width: PaneHeaderMetrics.modifiedDotSize, height: PaneHeaderMetrics.modifiedDotSize)
                            .accessibilityHidden(true)
                    }
                    if !compact && !segment.detail.isEmpty {
                        Text(segment.detail)
                            .font(Typography.font(ModelineMetrics.detailStep))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .anatomyPart("modeline.detail", text: segment.detail, font: ModelineMetrics.detailStep)
                    }
                }
            }
        }
        .frame(height: barHeight)
        .contentShape(Rectangle())
        .anatomyPart("modeline.segment", text: "\(segment.kind): \(words)")
    }

    private var modePill: some View {
        let (bg, fg) = modeColors
        return Text(segment.text)
            .font(Typography.font(ModelineMetrics.detailStep, weight: .semibold))
            .foregroundStyle(fg)
            .anatomyPart("modeline.modeText", text: segment.text, font: ModelineMetrics.detailStep)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.hairline)
            .background(RoundedRectangle(cornerRadius: Radius.sm).fill(bg))
            .anatomyPart("modeline.modePill", text: segment.text)
    }

    @ViewBuilder
    private var mark: some View {
        if let state = segment.state {
            StateMark(state: state)
                .frame(width: Self.stateMarkSize, height: Self.stateMarkSize)
                .frame(width: Self.markSize, height: Self.markSize)
        } else if let symbol = Self.symbol(for: segment.icon, drop: segment.drop, kind: segment.kind) {
            Image(systemName: symbol)
                .font(Typography.font(.caption, weight: .medium))
                .frame(width: Self.markSize, height: Self.markSize)
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)
        }
    }

    /// Semantic role colours tint only the small mark/icon while label text stays neutral `text` or `text_muted`.
    static func iconColor(for segment: Wire.StatusBarSegment, theme: ThemeColors) -> Color {
        switch segment.icon {
        case "error": return theme.roleColor(.failure)
        case "warning": return theme.roleColor(.warning)
        case "notices": return segment.drop == 0 ? theme.roleColor(.failure) : theme.roleColor(.warning)
        case "mcp": return segment.kind == "mcp" && segment.drop == 0 ? theme.roleColor(.warning) : theme.roleColor(.done)
        case "problem", "minga_edit", "plan_limit": return rgbColor(segment.fgColor)
        default: return theme.roleColor(.textMuted)
        }
    }

    /// Label text stays neutral `text` or `text_muted` for built-in segments so busy bars remain calm and AA-legible across all themes; user custom segments retain their BEAM-sent colour.
    static func labelForeground(for segment: Wire.StatusBarSegment, theme: ThemeColors) -> Color {
        if isQuietMetadata(segment) { return theme.roleColor(.textMuted) }
        if isNeutralLabelSegment(segment) { return theme.roleColor(.text) }
        return rgbColor(segment.fgColor)
    }

    private var iconColor: Color {
        Self.iconColor(for: segment, theme: theme)
    }

    private var words: String {
        compact ? (segment.compact ?? "") : segment.text
    }

    private var labelForeground: Color {
        Self.labelForeground(for: segment, theme: theme)
    }

    private static func rgbColor(_ value: UInt32) -> Color {
        Color(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }

    private var modeColors: (Color, Color) {
        switch mode {
        case .normal: return (theme.modeNormalBg, theme.modeNormalFg)
        case .insert: return (theme.modeInsertBg, theme.modeInsertFg)
        case .visual: return (theme.modeVisualBg, theme.modeVisualFg)
        case .command, .operatorPending, .search, .replace, .unknown:
            return (theme.modelineInfoBg, theme.modelineInfoFg)
        }
    }

    private var tooltip: String {
        let meaning = segment.label.isEmpty ? segment.text : segment.label
        return segment.key.isEmpty ? meaning : "\(meaning) · \(segment.key)"
    }

    private var accessibilityLabel: String {
        segment.label.isEmpty ? segment.text : segment.label
    }
}

private struct ModelineSegmentButtonStyle: ButtonStyle {
    let textColor: Color
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        let opacity: Double = configuration.isPressed ? 0.14 : (isHovered ? 0.08 : 0)
        configuration.label
            .background {
                if opacity > 0 {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(textColor.opacity(opacity))
                        .padding(.horizontal, -Spacing.xs)
                        .padding(.vertical, Spacing.xs)
                }
            }
    }
}

/// Draws a state in its token shape and colour (docs/design/marks.md). The orbit turns only while Reduce Motion is off.
public struct StateMark: View {
    public let state: SpineState
    /// Draws the state's shape in another colour, such as the install drawer's orbit in the waiting colour.
    public let color: Color?
    @Environment(\.themeColors) private var theme
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.motionPaused) private var motionPaused

    /// The orbit stands still under Reduce Motion and while the host captures frames.
    private var reduceMotion: Bool { systemReduceMotion || motionPaused }

    public init(state: SpineState, color: Color? = nil) {
        self.state = state
        self.color = color
    }

    public var body: some View {
        let color = color ?? theme.stateColor(state)
        Group {
            switch state.shape {
            case .orbit:
                TimelineView(.animation(paused: reduceMotion)) { context in
                    Circle()
                        .trim(from: 0, to: 0.7)
                        .stroke(color, style: StrokeStyle(lineWidth: Spacing.pixel * 1.5, lineCap: .round))
                        .rotationEffect(.degrees(reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360))
                }
            case .haloDot:
                ZStack {
                    Circle().stroke(color.opacity(0.45), lineWidth: Spacing.pixel)
                    Circle().fill(color).padding(Spacing.hairline)
                }
            case .hollowDot:
                Circle().stroke(color, lineWidth: Spacing.pixel * 1.5)
            case .circledCross:
                FailureMark(color: color)
            case .solidDot:
                Circle().fill(color)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: state)
        .accessibilityLabel(state.accessibilityLabel)
    }
}

/// The circled X from `docs/design/marks/state-failed.svg`, scaled to fit its mark box.
struct FailureMark: View {
    let color: Color

    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let x = size.width / 2
            let y = size.height / 2
            // The SVG's 16-unit geometry expressed as fractions of the mark's side.
            let radius = side * 0.4
            let arm = side * 0.13125
            var mark = Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
            mark.move(to: CGPoint(x: x - arm, y: y - arm))
            mark.addLine(to: CGPoint(x: x + arm, y: y + arm))
            mark.move(to: CGPoint(x: x + arm, y: y - arm))
            mark.addLine(to: CGPoint(x: x - arm, y: y + arm))
            context.stroke(mark, with: .color(color), style: StrokeStyle(lineWidth: side * 0.10625, lineCap: .round))
        }
    }
}
