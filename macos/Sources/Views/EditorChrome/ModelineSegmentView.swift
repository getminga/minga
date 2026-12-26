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

            for (index, item) in left.enumerated() where item.segment.kind == "mode" || item.segment.kind == "needs_you" {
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
        return (detailStep, segment.isBold)
    }

    /// The width of one segment as `ModelineSegmentView` draws it, in its full or compact form: its mark or icon, its words, and its detail.
    public static func width(_ segment: Wire.StatusBarSegment, compact: Bool) -> CGFloat {
        if segment.kind == "mode" {
            return textWidth(segment.text, weight: .semibold) + 2 * Spacing.sm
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

/// One modeline segment: the mode pill, or an icon (a state's mark, or the picture for the BEAM's icon name) before the words and the dimmer detail.
///
/// A segment with a command is a button that runs it, the same command its key runs. The tooltip names what the segment means and its key ("1 task needs you · SPC a a"); VoiceOver reads the meaning as the label and the key as the hint.
struct ModelineSegmentView: View {
    let segment: Wire.StatusBarSegment
    let compact: Bool
    let mode: EditorMode
    let barHeight: CGFloat
    let sendAction: ViewActionHandler<StatusBarView.Action>?

    @Environment(\.themeColors) private var theme

    /// The side of the box a state mark or icon sits in.
    static let markSize: CGFloat = Typography.Step.body.rawValue

    /// The side of a state's mark inside that box.
    static let stateMarkSize: CGFloat = Typography.Step.caption.rawValue

    /// True when the segment draws a mark or an icon before its words.
    static func hasMark(_ segment: Wire.StatusBarSegment) -> Bool {
        segment.state != nil || symbol(for: segment.icon) != nil
    }

    /// The SF Symbol for each icon name the BEAM sends (docs/GUI_PROTOCOL.md, `ModelineSegments`); nil for none or a name this build does not know.
    static func symbol(for icon: String) -> String? {
        switch icon {
        case "file": return "doc"
        case "minga": return "sparkles"
        case "minga_edit": return "pencil.line"
        case "branch": return "arrow.triangle.branch"
        case "error": return "xmark.circle.fill"
        case "warning": return "exclamationmark.triangle.fill"
        case "problem": return "exclamationmark.octagon.fill"
        case "filetype": return "chevron.left.forwardslash.chevron.right"
        case "mcp": return "powerplug"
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

    var body: some View {
        if segment.command.isEmpty {
            content
                .help(tooltip)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
        } else {
            Button(action: { sendAction?(.executeCommand(name: segment.command)) }) {
                content
            }
            .buttonStyle(.plain)
            .help(tooltip)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(segment.key.isEmpty ? "" : "Press \(segment.key)")
            .pointingHandCursor()
        }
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
            } else {
                let (step, semibold) = ModelineMetrics.face(segment)
                let (displayName, isUnsaved) = Self.splitUnsavedMarker(words, kind: segment.kind)
                HStack(spacing: Spacing.sm) {
                    mark
                    if !displayName.isEmpty {
                        Text(displayName)
                            .font(Typography.font(step, weight: semibold ? .semibold : .regular))
                            .foregroundStyle(foreground)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if isUnsaved {
                        Circle()
                            .fill(foreground)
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
        } else if let symbol = Self.symbol(for: segment.icon) {
            Image(systemName: symbol)
                .font(Typography.font(.caption, weight: .medium))
                .frame(width: Self.markSize, height: Self.markSize)
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)
        }
    }

    /// Error and warning icons take their role; problems and Minga's edits take the segment's own colour; every other icon is muted, so the words lead.
    private var iconColor: Color {
        switch segment.icon {
        case "error": return theme.roleColor(.failure)
        case "warning": return theme.roleColor(.warning)
        case "problem", "minga_edit", "plan_limit": return foreground
        default: return theme.roleColor(.textMuted)
        }
    }

    private var words: String {
        compact ? (segment.compact ?? "") : segment.text
    }

    /// A state segment draws in its state's role; others in the colour the BEAM resolved from its role.
    private var foreground: Color {
        if let state = segment.state { return theme.stateColor(state) }
        return color(segment.fgColor)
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

    private func color(_ value: UInt32) -> Color {
        Color(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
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
