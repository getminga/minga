import AppKit
import Foundation
import MingaProtocol
import SwiftUI

/// One output list below the editor. Its keyboard commands stay on the BEAM's editor responder.
public struct OutputDrawerView: View {
    public struct Action: Equatable, Sendable {
        public let offer: UInt64
        public let streamInstance: UInt32
        public let intent: Wire.OutputDrawerIntent
    }

    private let state: OutputDrawerState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat
    @Environment(\.themeColors) private var theme
    @GestureState private var resizeTranslation: CGFloat = 0

    public init(state: OutputDrawerState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
        self.state = state
        self.sendAction = sendAction
        self.availableHeight = availableHeight
    }

    public var body: some View {
        if let presented = state.presentation {
            let height = Self.height(percent: presented.heightPercent, available: availableHeight)
            VStack(spacing: 0) {
                resizeHandle(presented, height: height)
                // A narrow drawer keeps every control as its icon and key; the tooltips keep the words.
                ViewThatFits(in: .horizontal) {
                    header(presented, compact: false)
                    header(presented, compact: true)
                }
                .padding(.horizontal, Spacing.xl)
                .frame(maxWidth: .infinity, minHeight: OutputDrawerMetrics.headerHeight, alignment: .leading)
                // The header is set apart by a subtle fill, not a rule.
                .background(theme.editorFg.opacity(OutputDrawerFill.header))
                .anatomyPart("drawer.header")

                OutputDrawerRows(state: state, presentation: presented) {
                    emit($0, from: presented)
                }
                .id(Identity(offer: presented.offer, stream: presented.streamInstance))
            }
            .disabled(sendAction == nil)
            .frame(height: Self.clamp(height - resizeTranslation, available: availableHeight))
            .background(theme.editorBg)
            .anatomyPart("drawer")
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("output-drawer")
        }
    }

    /// Uses the editor column's measured height; the editor still reports its actual row fit.
    public static func height(percent: UInt8, available: CGFloat) -> CGFloat {
        clamp(available * CGFloat(percent) / 100, available: available)
    }

    private static func clamp(_ height: CGFloat, available: CGFloat) -> CGFloat {
        min(max(height, 100), available * 0.6)
    }

    private struct Identity: Hashable {
        let offer: UInt64
        let stream: UInt32
    }

    private func resizeHandle(_ presented: OutputDrawerState.Presentation, height: CGFloat) -> some View {
        Rectangle()
            .fill(presented.focused ? theme.accent : theme.treeSeparatorFg)
            .frame(height: Spacing.pixel)
            .padding(.vertical, Spacing.hairline)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: Spacing.pixel)
                    .updating($resizeTranslation) { value, translation, _ in translation = value.translation.height }
                    .onEnded { value in
                        guard availableHeight > 0 else { return }
                        let percent = (height - value.translation.height) / availableHeight * 100
                        resize(to: Int(percent.rounded()), from: presented)
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("Output drawer height")
            .accessibilityValue("\(presented.heightPercent) percent")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(to: Int(presented.heightPercent) + 5, from: presented)
                case .decrement: resize(to: Int(presented.heightPercent) - 5, from: presented)
                @unknown default: break
                }
            }
    }

    private func resize(to percent: Int, from presented: OutputDrawerState.Presentation) {
        emit(.resize(UInt8(min(max(percent, 10), 60))), from: presented)
    }

    /// Title, then the filters as pills that read in words with their real keys, then following and close.
    private func header(_ presented: OutputDrawerState.Presentation, compact: Bool) -> some View {
        HStack(spacing: OutputDrawerMetrics.headerGap) {
            Text(presented.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(theme.editorFg)
                .accessibilityAddTraits(.isHeader)
                .anatomyPart("drawer.title", text: presented.title, font: .emphasis)
                .fixedSize()
            OutputDrawerPill(
                label: presented.levelLabel, symbol: "line.3.horizontal.decrease.circle", key: "l",
                help: "Choose which levels to show", compact: compact
            ) { emit(.openLevels, from: presented) }
            .accessibilityLabel("Levels")
            .accessibilityValue(presented.levelLabel)
            OutputDrawerPill(
                label: presented.subsystemLabel, symbol: "square.stack", key: "s",
                help: "Choose which sources to show", compact: compact
            ) { emit(.openSubsystems, from: presented) }
            .accessibilityLabel("Sources")
            .accessibilityValue(presented.subsystemLabel)
            OutputDrawerPill(
                label: presented.query.isEmpty ? "Search" : "\u{201C}\(presented.query)\u{201D}",
                symbol: "magnifyingglass", key: "/",
                help: presented.query.isEmpty ? "Search messages" : "Search messages for \(presented.query)",
                compact: compact
            ) { emit(.openQuery, from: presented) }
            .accessibilityLabel("Search messages")
            .accessibilityValue(presented.query)
            if presented.filtersChanged {
                OutputDrawerPill(
                    label: "Reset filters", symbol: "arrow.counterclockwise", key: "r",
                    help: "Reset filters", compact: compact
                ) { emit(.resetFilters, from: presented) }
                .accessibilityLabel("Reset filters")
            }
            Spacer(minLength: 0)
            if presented.follow {
                OutputDrawerPill(
                    label: "Following", symbol: "arrow.down.to.line", key: "G",
                    help: "Following the latest output", compact: compact
                ) { emit(.latest, from: presented) }
                .accessibilityLabel("Following the latest output")
            } else {
                OutputDrawerPill(
                    label: "Latest", symbol: "pin", key: "G",
                    help: "Held. Jump to the latest output", compact: compact
                ) { emit(.latest, from: presented) }
                .accessibilityLabel("Jump to latest output")
                .accessibilityValue("Held")
            }
            OutputDrawerPill(
                label: "Close", symbol: "xmark", key: "q", help: "Close \(presented.title)", compact: compact
            ) { emit(.close, from: presented) }
            .accessibilityLabel("Close \(presented.title)")
        }
    }

    fileprivate static let levels = ["Debug", "Info", "Warning", "Error"]
    fileprivate static let subsystems = ["Editor", "LSP", "Parser", "Git", "Render", "Agent", "Zig", "GUI"]

    fileprivate static func label(for level: MessageLevel) -> String {
        let index = Int(level.rawValue)
        return levels.indices.contains(index) ? levels[index] : "Unknown severity"
    }

    fileprivate static func label(for subsystem: MessageSubsystem) -> String {
        let index = Int(subsystem.rawValue)
        return subsystems.indices.contains(index) ? subsystems[index] : "Unknown subsystem"
    }

    /// Routes the intent using the offer that drew the control, not whatever offer now occupies its place.
    func emit(_ intent: Wire.OutputDrawerIntent, from presented: OutputDrawerState.Presentation) {
        guard let current = state.presentation, current.offer == presented.offer,
              current.streamInstance == presented.streamInstance else { return }
        switch intent {
        case .visit(let id):
            guard state.row(id: id)?.hasSource == true else { return }
        case .select(let id), .scrolledAway(let id, _), .viewport(let id, _):
            guard state.row(id: id) != nil else { return }
        default: break
        }
        sendAction?(Action(offer: presented.offer, streamInstance: presented.streamInstance, intent: intent))
    }
}

/// The viewport may get ahead of its committed hold. Only a new offer or a
/// committed resume can replace a valid local reading position.
struct OutputDrawerScroll {
    enum Destination: Equatable {
        case top(UInt32)
        case bottom(UInt32)
    }

    private(set) var readingAnchor: UInt32?
    private var scrollSequence: UInt32 = 0
    private var appliedResume: UInt32?
    private var reportedAnchor: UInt32?
    private var reportedResume: UInt32 = 0

    mutating func hold(at id: UInt32) -> UInt32? {
        guard readingAnchor != id else { return nil }
        readingAnchor = id
        scrollSequence = scrollSequence == UInt32.max ? 1 : scrollSequence + 1
        return scrollSequence
    }

    mutating func observe(at id: UInt32, presentation: OutputDrawerState.Presentation) -> Bool {
        if !presentation.follow { readingAnchor = id }
        guard reportedAnchor != id || reportedResume != presentation.resumeGeneration else { return false }
        reportedAnchor = id
        reportedResume = presentation.resumeGeneration
        return true
    }

    mutating func update(
        state: OutputDrawerState, previous: OutputDrawerState.Presentation?,
        newestChanged: Bool, firstVisible: UInt32?, selectionVisible: Bool, isUserScrolling: Bool
    ) -> Destination? {
        guard let next = state.presentation else { return nil }
        if appliedResume == nil {
            scrollSequence = next.scrollSequence
            appliedResume = next.resumeGeneration
        }
        if previous == nil {
            readingAnchor = next.follow || next.anchorID == 0 ? nil : state.clampedAnchor(next.anchorID)
            if let readingAnchor { return .top(readingAnchor) }
            return state.rows.last.map { .bottom($0.id) }
        }

        let settled = next.scrollSequence == scrollSequence
        if next.follow, settled, next.resumeGeneration != appliedResume {
            appliedResume = next.resumeGeneration
            readingAnchor = nil
            return state.rows.last.map { .bottom($0.id) }
        }

        if let previous, !next.follow, settled, next.resumeGeneration == previous.resumeGeneration,
           next.selectedID != previous.selectedID, next.hasSameFilter(as: previous),
           state.row(id: previous.selectedID) != nil, state.row(id: next.selectedID) != nil,
           !selectionVisible {
            readingAnchor = next.selectedID
            return .top(next.selectedID)
        }

        if let readingAnchor {
            let clamped = state.clampedAnchor(readingAnchor)
            self.readingAnchor = clamped
            return clamped == readingAnchor ? nil : clamped.map(Destination.top)
        }
        if !next.follow {
            readingAnchor = firstVisible ?? (next.anchorID == 0 ? nil : state.clampedAnchor(next.anchorID))
            return nil
        }
        if newestChanged, !isUserScrolling {
            return state.rows.last.map { .bottom($0.id) }
        }
        return nil
    }
}

/// SwiftUI owns viewport geometry, not the filter, selected item, or follow fact.
private struct OutputDrawerRows: View {
    let state: OutputDrawerState
    let presentation: OutputDrawerState.Presentation
    let send: (Wire.OutputDrawerIntent) -> Void

    @Environment(\.themeColors) private var theme
    @State private var position = ScrollPosition(idType: UInt32.self)
    @State private var atBottom = true
    @State private var phase = ScrollPhase.idle
    @State private var visibleIDs: [UInt32] = []
    @State private var scroll = OutputDrawerScroll()

    private struct Target: Equatable {
        let presentation: OutputDrawerState.Presentation
        let first: UInt32?
        let newest: UInt32?
    }

    var body: some View {
        if state.rows.isEmpty {
            Text("No matching messages")
                .font(Typography.font(.body))
                .foregroundStyle(theme.chromeSecondaryFg)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.sm)
        } else {
            let target = Target(presentation: presentation, first: state.rows.first?.id, newest: state.rows.last?.id)
            ScrollView {
                // A hairline of the drawer's background between rows keeps each row's fill separate.
                LazyVStack(alignment: .leading, spacing: Spacing.hairline) {
                    ForEach(state.rows) { row in
                        rowView(row)
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, Spacing.xs)
            }
            .scrollPosition($position, anchor: .top)
            .onChange(of: target, initial: true, applyScrollTarget)
            .onScrollTargetVisibilityChange(idType: UInt32.self, threshold: 0.01) { ids in
                visibleIDs = ids
                if isUserScrolling {
                    reportReadingAnchor()
                } else {
                    reportObservedViewport()
                }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY >= geometry.contentSize.height - Spacing.pixel
            } action: { _, bottom in
                atBottom = bottom
                if isUserScrolling { reportReadingAnchor() }
            }
            .onScrollPhaseChange { old, next, context in
                phase = next
                if next == .idle, old == .interacting || old == .decelerating || old == .tracking {
                    atBottom = context.geometry.visibleRect.maxY >= context.geometry.contentSize.height - Spacing.pixel
                    reportReadingAnchor()
                }
            }
        }
    }

    private var isUserScrolling: Bool {
        phase == .interacting || phase == .decelerating || phase == .tracking
    }

    private func reportReadingAnchor() {
        guard !presentation.follow || !atBottom,
              let id = visibleIDs.min() ?? position.viewID(type: UInt32.self),
              state.row(id: id) != nil, let sequence = scroll.hold(at: id) else { return }
        send(.scrolledAway(id, sequence: sequence))
    }

    private func reportObservedViewport() {
        guard !isUserScrolling, let id = visibleIDs.min(),
              state.row(id: id) != nil, scroll.observe(at: id, presentation: presentation) else { return }
        send(.viewport(id, resumeGeneration: presentation.resumeGeneration))
    }

    private func applyScrollTarget(_ old: Target, _ new: Target) {
        // On initial appearance SwiftUI supplies the same value as both arguments.
        // A covered drawer has a new identity and hydrates from the committed anchor.
        switch scroll.update(
            state: state, previous: old == new ? nil : old.presentation,
            newestChanged: old.newest != new.newest, firstVisible: visibleIDs.min(),
            selectionVisible: visibleIDs.contains(new.presentation.selectedID), isUserScrolling: isUserScrolling
        ) {
        case .top(let id): position.scrollTo(id: id, anchor: .top)
        case .bottom(let id):
            position.scrollTo(id: id, anchor: .bottom)
            if old != new, old.newest == new.newest, atBottom { reportObservedViewport() }
        case nil: reportObservedViewport()
        }
    }

    private func rowView(_ row: Wire.OutputDrawerRow) -> some View {
        let selected = row.id == presentation.selectedID
        let level = OutputDrawerView.label(for: row.level)
        let subsystem = OutputDrawerView.label(for: row.subsystem)
        let time = String(format: "%02d:%02d:%02d", Int(row.tsSecs / 3600), Int((row.tsSecs / 60) % 60), Int(row.tsSecs % 60))
        let text = OutputDrawerText(row.text)
        let edge = OutputDrawerFill.marksEdge(row.level) || selected
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: Spacing.lg) {
                Button {
                    send(.select(row.id))
                } label: {
                    HStack(alignment: .center, spacing: Spacing.lg) {
                        Image(systemName: severitySymbol(row.level))
                            .font(Typography.font(.title, weight: .semibold))
                            .foregroundStyle(levelColor(row.level))
                            .frame(width: OutputDrawerMetrics.iconWidth)
                            .accessibilityHidden(true)
                        // A long message wraps within its own column, so every line of it starts under its first word.
                        messageText(text.message)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        rowMetadata(subsystem: subsystem, time: time)
                            .fixedSize()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(level), \(text.message), \(subsystem), \(time)")
                .accessibilityAddTraits(selected ? .isSelected : [])
                if row.hasSource {
                    Button {
                        send(.visit(row.id))
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(Typography.font(.body, weight: .medium))
                            .foregroundStyle(theme.editorFg)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open location")
                    .help("Open where this came from (Enter)")
                }
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.sm)
            .frame(minHeight: OutputDrawerMetrics.rowHeight)
            if let trace = text.trace {
                // The block starts under the message text: the row inset, the icon column and the gap after it.
                Button {
                    send(.select(row.id))
                } label: {
                    traceBlock(trace)
                }
                .buttonStyle(.plain)
                .padding(.leading, Spacing.xl + OutputDrawerMetrics.iconWidth + Spacing.lg)
                .padding(.trailing, Spacing.xl)
                .padding(.bottom, OutputDrawerMetrics.traceBottom)
            }
        }
        // Each row sits on its own subtle fill; warnings and errors keep their tint under the selection.
        .background {
            ZStack {
                Rectangle().fill(rowFill(row.level))
                if selected {
                    Rectangle().fill(theme.treeSelectionBg.opacity(OutputDrawerFill.selected))
                }
            }
        }
        .overlay(alignment: .leading) {
            if edge {
                Rectangle()
                    .fill(levelColor(row.level))
                    .frame(width: TasksDrawerMetrics.selectionEdgeWidth)
                    .allowsHitTesting(false)
            }
        }
        .anatomyPart("listRow")
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("output-drawer-row-\(row.id)")
    }

    private func rowMetadata(subsystem: String, time: String) -> some View {
        HStack(alignment: .center, spacing: Spacing.lg) {
            Text(subsystem)
                .font(Typography.font(.small))
                .padding(.horizontal, OutputDrawerMetrics.chipSide)
                .padding(.vertical, Spacing.hairline)
                .background(theme.editorFg.opacity(OutputDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.sm))
            Text(time)
                .font(Typography.font(.body))
                .monospacedDigit()
        }
        .foregroundStyle(theme.chromeSecondaryFg)
        .lineLimit(1)
    }

    private func messageText(_ text: String) -> some View {
        Text(text)
            .font(Typography.font(.emphasis))
            .foregroundStyle(theme.editorFg)
            .fixedSize(horizontal: false, vertical: true)
            .anatomyPart("listRow.title", text: text, font: .emphasis)
    }

    /// A stack trace keeps its own lines and indentation in an inset block under the message.
    private func traceBlock(_ trace: String) -> some View {
        Text(trace)
            .font(Typography.font(.body, design: .monospaced))
            .lineSpacing(OutputDrawerMetrics.traceLineSpacing)
            .foregroundStyle(theme.editorFg.opacity(OutputDrawerFill.traceText))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, Spacing.md)
            .background(theme.editorBg.opacity(OutputDrawerFill.traceBlock), in: RoundedRectangle(cornerRadius: Radius.md))
            .accessibilityLabel("Stack trace")
            .accessibilityValue(trace)
    }

    private func rowFill(_ level: MessageLevel) -> Color {
        switch level {
        case .warning: return theme.gutterWarningFg.opacity(OutputDrawerFill.tint)
        case .error: return theme.gutterErrorFg.opacity(OutputDrawerFill.tint)
        default: return theme.editorFg.opacity(OutputDrawerFill.row)
        }
    }

    private func severitySymbol(_ level: MessageLevel) -> String {
        switch level {
        case .debug: "ant"
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        default: "circle"
        }
    }

    private func levelColor(_ level: MessageLevel) -> Color {
        switch level {
        case .warning: theme.gutterWarningFg
        case .error: theme.gutterErrorFg
        default: theme.chromeSecondaryFg
        }
    }
}

/// The message's first line, and any lines after it, such as a stack trace, set apart in their own block.
struct OutputDrawerText: Equatable {
    let message: String
    let trace: String?

    init(_ text: String) {
        let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        message = String(lines.first ?? "")
        let rest = lines.count > 1 ? String(lines[1]).trimmingCharacters(in: .newlines) : ""
        trace = rest.trimmingCharacters(in: .whitespaces).isEmpty ? nil : rest
    }
}

/// The opacities of the drawer's fills over the editor background, from faintest to strongest.
enum OutputDrawerFill {
    static let row = 0.035
    static let header = 0.045
    static let chip = 0.08
    static let tint = 0.12
    static let selected = 0.45
    static let traceBlock = 0.6
    static let traceText = 0.85
    static func marksEdge(_ level: MessageLevel) -> Bool {
        level == .warning || level == .error
    }
}

/// The drawer's measurements from the Chrome_Type proposal (docs/design/anatomy.md, "Output row").
/// Heights are frame metrics with no token; the side insets that fall between two Spacing steps are built from tokens.
enum OutputDrawerMetrics {
    /// 42pt: the header band, room for a 24pt pill with 9pt above and below.
    static let headerHeight: CGFloat = 42
    /// 10pt between header items, between the `md` and `lg` steps.
    static let headerGap = Spacing.md + Spacing.hairline
    /// 24pt: every pill, wide or compact; its 12pt corners (`Radius.xl`) make it fully round.
    static let pillHeight: CGFloat = 24
    /// 11pt each side of a pill's contents.
    static let pillSide = Spacing.lg - Spacing.pixel
    /// 32pt: the shortest row; a wrapped message grows it.
    static let rowHeight: CGFloat = 32
    /// 14pt: the severity icon's column, the `title` step.
    static let iconWidth = Typography.Step.title.rawValue
    /// 7pt each side of the source chip's word.
    static let chipSide = Spacing.md - Spacing.pixel
    /// 10pt under a stack trace block.
    static let traceBottom = Spacing.md + Spacing.hairline
    /// 18pt from one trace line to the next.
    static let traceLineHeight: CGFloat = 18
    /// The extra space SwiftUI adds between trace lines to reach `traceLineHeight` from the font's own line height.
    static let traceLineSpacing: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        return max(0, traceLineHeight - (font.ascender - font.descender + font.leading))
    }()
}

/// One filter or action in the drawer header: an icon, its words and its real key, with a tooltip.
private struct OutputDrawerPill: View {
    let label: String
    let symbol: String
    let key: String
    let help: String
    let compact: Bool
    let action: () -> Void
    @Environment(\.themeColors) private var theme

    init(label: String, symbol: String, key: String, help: String, compact: Bool, action: @escaping () -> Void) {
        self.label = label
        self.symbol = symbol
        self.key = key
        self.help = help
        self.compact = compact
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.md) {
                Image(systemName: symbol)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.chromeSecondaryFg)
                    .accessibilityHidden(true)
                if !compact {
                    Text(label)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(theme.editorFg)
                }
                Text(key)
                    .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.accent)
                    .accessibilityHidden(true)
            }
            .font(Typography.font(.body))
            .padding(.horizontal, OutputDrawerMetrics.pillSide)
            .frame(height: OutputDrawerMetrics.pillHeight)
            .background(theme.editorFg.opacity(OutputDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.xl))
            .contentShape(RoundedRectangle(cornerRadius: Radius.xl))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("\(help) (\(key))")
    }
}
