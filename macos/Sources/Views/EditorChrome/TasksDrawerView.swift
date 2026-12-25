import AppKit
import CoreText
import MingaProtocol
import SwiftUI

/// `*minga-tasks*`: every task Minga is working on, in a bottom drawer that is a real split of the window.
///
/// The BEAM decides every word, the order, the selection and the actions (`Wire.TasksDrawer`); this view lays them out
/// by the "Drawer" and "List row" anatomy in `docs/design/anatomy.md`. A click names the row it hit by identity and
/// what it did there, so it acts on the task the user saw even when rows move.
public struct TasksDrawerView: View {
    public enum Action: Equatable, Sendable {
        /// `select`, an approval key (`y`, `a`, `t`, `n`), or `q` with an empty row id to close the drawer.
        case rowAction(rowID: String, action: String, offer: UInt64 = 0, targetVisible: Bool = false)
        case openActMenu(rowID: String, offer: UInt64)
    }

    public init(state: TasksDrawerState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
        self.state = state
        self.sendAction = sendAction
        self.availableHeight = availableHeight
    }

    public let state: TasksDrawerState
    public let sendAction: ViewActionHandler<Action>?
    /// Height of the window's content column, for the drawer's share of it.
    public let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme
    @State private var dragStartShare: CGFloat?

    public var body: some View {
        let drawer = state.drawer
        VStack(spacing: 0) {
            divider
            header(drawer)
            GeometryReader { geometry in
                let columns = TasksDrawerColumns(rows: drawer.rows, width: geometry.size.width)
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: drawer.view == .list && drawer.empty == nil ? ListDrawerMetrics.rowGap : 0) {
                            if drawer.view == .list, let empty = drawer.empty {
                                emptyBody(empty)
                                    .padding(.horizontal, Spacing.lg)
                            } else if drawer.view == .list {
                                ForEach(drawer.rows) { row in
                                    TasksDrawerRowView(
                                        row: row, columns: columns, focused: drawer.focused, sendAction: sendAction,
                                        requestPresentation: drawer.prompt.isEmpty && row.approvalOffer != 0
                                            ? state.requestPresentation : nil
                                    )
                                    .id(row.id)
                                }
                            } else {
                                viewBody(drawer)
                                    .padding(.horizontal, ListDrawerMetrics.sideInset)
                            }
                        }
                        .padding(.vertical, Spacing.sm)
                        .modernOverlayScrollbars()
                    }
                    .modifier(RetainListDrawerViewport(
                        viewport: state.viewport,
                        key: drawer.visible ? .tasks(view: drawer.view, title: drawer.viewTitle, offset: drawer.viewOffset,
                                                   selected: selectedID(drawer), emptySelection: drawer.empty?.selected) : nil
                    ) {
                        if drawer.view == .list, let id = selectedID(drawer) { proxy.scrollTo(id) }
                    })
                }
            }
            if !drawer.prompt.isEmpty {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(theme.stateColor(.needsYou).opacity(0.45))
                        .frame(height: Spacing.pixel)
                    Text(drawer.prompt)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .font(Typography.font(.emphasis, weight: .semibold))
                        .foregroundStyle(theme.stateColor(.needsYou))
                        .padding(.horizontal, ListDrawerMetrics.sideInset)
                        .padding(.vertical, Spacing.sm)
                        .frame(maxWidth: .infinity, minHeight: ListDrawerMetrics.rowHeight, alignment: .leading)
                        .anatomyPart("drawer.prompt", text: drawer.prompt, font: .emphasis)
                        .background {
                            if drawer.focused {
                                ApprovalKeyboardDrawProbe(state: state.requestPresentation, offer: drawer.keyOffer)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
        }
        .frame(height: max(availableHeight * state.heightShare, ListDrawerMetrics.minimumHeight))
        .background(theme.popupBg)
        .background(alignment: .topLeading) {
            ApprovalKeyboardDrawProbe(state: state.keyboardPresentation, offer: drawer.focused ? drawer.keyOffer : nil)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
        }
        // A click on empty space gives the drawer the keyboard; rows and actions handle their own clicks first.
        .contentShape(Rectangle())
        .onTapGesture { sendAction?(.rowAction(rowID: "", action: "focus")) }
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(drawer.title)
    }

    private func selectedID(_ drawer: Wire.TasksDrawer) -> String? {
        drawer.rows.first(where: \.isSelected)?.id
    }

    /// The empty state (docs/design/anatomy.md, "Empty state"): what happened, why, and the next steps, on the rows' leading edge.
    @ViewBuilder private func emptyBody(_ empty: Wire.EmptyList) -> some View {
        // One leading edge: the title and why line start where the action keys do, and the selection spans the list.
        EmptyListHeader(empty: empty, textColor: theme.popupFg, mutedColor: theme.popupSecondaryFg)
            .padding(.leading, EmptyStateMetrics.inset)
            .padding(.top, EmptyStateMetrics.inset)
            .padding(.bottom, EmptyStateMetrics.whyToActions)
        EmptyListActions(
            empty: empty, textColor: theme.popupFg, accentColor: theme.accent,
            selectionColor: TasksDrawerColors.selection(theme, focused: state.drawer.focused), selectedTextColor: theme.popupFg
        ) { action in
            sendAction?(.rowAction(rowID: "", action: "empty:\(action.id)"))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// One request's diff or one task's output, from the BEAM's scroll offset; a diff's lines in their colours.
    @ViewBuilder private func viewBody(_ drawer: Wire.TasksDrawer) -> some View {
        if drawer.view == .output {
            let parts = drawer.viewTitle.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                    let step: Typography.Step = index == 0 ? .emphasis : .body
                    Text(String(part))
                        .font(Typography.font(step, weight: index == 0 ? .semibold : .regular))
                        .foregroundStyle(index == 0 ? drawer.counts.first.map { theme.stateColor($0.state) } ?? theme.popupFg : theme.popupFg)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .anatomyPart(index == 0 ? "output.header" : "output.reference", text: String(part), font: step)
                }
            }
            .padding(.bottom, Spacing.sm)
        } else {
            // The approval header: the state and task in the state's colour, then the operation on the exact path
            // with its size, then the change's scope (board Batch2_minga_approval_diff).
            let parts = drawer.viewTitle.split(separator: "\n", omittingEmptySubsequences: false)
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                    let step: Typography.Step = index == 0 ? .emphasis : .body
                    Text(String(part))
                        .font(Typography.font(step, weight: index == 0 ? .semibold : .regular))
                        .foregroundStyle(index == 0 ? drawer.counts.first.map { theme.stateColor($0.state) } ?? theme.popupFg : theme.popupFg)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .anatomyPart(index == 0 ? "approval.header" : "approval.target", text: String(part), font: step)
                }
            }
            .background {
                if drawer.prompt.isEmpty && drawer.focused && drawer.view == .diff, !drawer.viewTitle.isEmpty {
                    ApprovalKeyboardDrawProbe(state: state.requestPresentation, offer: drawer.keyOffer)
                        .allowsHitTesting(false)
                }
            }
            .padding(.bottom, Spacing.sm)
        }
        let numberWidth = drawer.viewLineNumbers.filter { $0 != 0 }.map { String($0).count }.max() ?? 0
        LazyVStack(alignment: .leading, spacing: ListDrawerMetrics.monoRowSpacing) {
            ForEach(Array(drawer.viewLines.enumerated()).dropFirst(drawer.viewOffset), id: \.offset) { index, line in
                if drawer.view == .output {
                    Text(line.isEmpty ? " " : line)
                        .font(Typography.font(.body, design: .monospaced))
                        .lineSpacing(ListDrawerMetrics.monoLineSpacing)
                        .foregroundStyle(theme.popupFg)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .anatomyPart("output.body", text: line, font: .body)
                } else {
                    let number = index < drawer.viewLineNumbers.count ? drawer.viewLineNumbers[index] : 0
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                        if numberWidth > 0 {
                            // Padded in the monospaced face, so every number column is as wide as the largest number.
                            let digits = number == 0 ? "" : String(number)
                            Text(String(repeating: " ", count: max(numberWidth - digits.count, 0)) + digits)
                                .font(Typography.font(.body, design: .monospaced))
                                .lineSpacing(ListDrawerMetrics.monoLineSpacing)
                                .foregroundStyle(theme.popupSecondaryFg)
                                .fixedSize()
                                .accessibilityHidden(true)
                        }
                        Text(line.isEmpty ? " " : line)
                            .font(Typography.font(.body, design: .monospaced))
                            .lineSpacing(ListDrawerMetrics.monoLineSpacing)
                            .foregroundStyle(lineColor(line, diff: true))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .anatomyPart("approval.body", text: line, font: .body)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(number == 0 ? line : "line \(number) \(line)")
                }
            }
        }
    }

    private func lineColor(_ line: String, diff: Bool) -> Color {
        guard diff else { return theme.popupFg }
        if line.hasPrefix("+") { return theme.gitAddedFg }
        if line.hasPrefix("-") { return theme.gitDeletedFg }
        if line.hasPrefix("@@") { return theme.popupSecondaryFg }
        return theme.popupFg
    }

    private var divider: some View {
        Rectangle()
            .fill(theme.popupBorder)
            .frame(height: Spacing.pixel)
            .overlay(
                Color.clear
                    .frame(height: ListDrawerMetrics.dividerHitHeight)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
                    .onTapGesture(count: 2) { state.resizePresentation(to: ListDrawerMetrics.defaultShare) }
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                let start = dragStartShare ?? state.heightShare
                                dragStartShare = start
                                guard availableHeight > 0 else { return }
                                let next = start - value.translation.height / availableHeight
                                state.resizePresentation(to: next)
                            }
                            .onEnded { _ in dragStartShare = nil }
                    )
            )
            .anatomyPart("drawer.divider")
    }

    private func header(_ drawer: Wire.TasksDrawer) -> some View {
        ViewThatFits(in: .horizontal) {
            headerLine(drawer, compact: false)
            headerLine(drawer, compact: true)
            ScrollView(.horizontal) {
                headerLine(drawer, compact: true)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .scrollIndicators(.hidden)
        }
        .listDrawerHeader(surfaceFg: theme.popupFg)
    }

    private func headerLine(_ drawer: Wire.TasksDrawer, compact: Bool) -> some View {
        HStack(spacing: ListDrawerMetrics.headerGap) {
            Text(drawer.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.popupFg)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .anatomyPart("drawer.title", text: drawer.title, font: .emphasis)
            if !drawer.note.isEmpty {
                Text(drawer.note)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.popupSecondaryFg)
                    .lineLimit(1)
            }
            countGroups(drawer, spacing: compact ? Spacing.sm : Spacing.lg)
            Spacer(minLength: ListDrawerMetrics.headerGap)
            if drawer.focused || drawer.view == .output {
                hints(drawer, compact: compact)
            }
        }
    }

    private func countGroups(_ drawer: Wire.TasksDrawer, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(Array(drawer.counts.enumerated()), id: \.offset) { _, count in
                // Waiting and Stopped share their mark, so their counts carry the state word.
                let shown = count.state == .waiting || count.state == .stopped ? "\(count.count) \(count.state.word)" : "\(count.count)"
                HStack(spacing: Spacing.xs) {
                    StateMark(state: count.state)
                        .frame(width: TasksDrawerMetrics.countMarkSize, height: TasksDrawerMetrics.countMarkSize)
                    Text(shown)
                        .font(Typography.font(.body, weight: .semibold))
                        .foregroundStyle(theme.popupFg)
                        .anatomyPart("drawer.count", text: shown, font: .body)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(count.count) \(count.state.word)")
                .help("\(count.count) \(count.state.word)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func hints(_ drawer: Wire.TasksDrawer, compact: Bool) -> some View {
        HStack(spacing: compact ? Spacing.sm : ListDrawerMetrics.headerGap) {
            ForEach(Array(drawer.hints.enumerated()), id: \.offset) { _, hint in
                hintView(hint, drawer: drawer, compact: compact)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private func hintView(_ hint: Wire.TasksDrawer.Hint, drawer: Wire.TasksDrawer, compact: Bool) -> some View {
        let filterAction = hint.key == "/" || (hint.key == "esc" && hint.label == "Clear filter")
        let showLabel = !compact || filterAction || drawer.view == .output
        let pill = ListDrawerHintPill(
            key: hint.key, label: hint.label, showLabel: showLabel,
            surfaceFg: theme.popupFg
        )
        .anatomyPart("drawer.hint", text: showLabel ? "\(hint.label) \(hint.key)" : hint.key, font: .body)
        .accessibilityLabel("\(hint.label) \(hint.key)")
        if drawer.view == .diff && !drawer.prompt.isEmpty && ["y", "a", "t", "n"].contains(hint.key) {
            // An answer clicked in the diff names the diff's offer and whether its question was drawn whole, like the key.
            Button {
                sendAction?(.rowAction(rowID: "", action: hint.key, offer: drawer.keyOffer,
                                       targetVisible: state.requestPresentation.visibleOffer == drawer.keyOffer))
            } label: { pill }
                .buttonStyle(.plain)
                .accessibilityLabel(hint.label)
        } else if drawer.view == .diff && hint.key == "esc" {
            Button { sendAction?(.rowAction(rowID: "", action: "q")) } label: { pill }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to the tasks list")
        } else if drawer.view == .output && ["r", "f", "↩", "q"].contains(hint.key) {
            Button { sendAction?(.rowAction(rowID: "", action: hint.key, offer: drawer.keyOffer)) } label: { pill }
                .buttonStyle(.plain)
                .accessibilityLabel(hint.label)
        } else if hint.key == "q" {
            Button { sendAction?(.rowAction(rowID: "", action: "q")) } label: { pill }
                .buttonStyle(.plain)
                .accessibilityLabel("Close the tasks drawer")
        } else if filterAction {
            Button { sendAction?(.rowAction(rowID: "", action: hint.key)) } label: { pill }
                .buttonStyle(.plain)
                .accessibilityLabel(hint.label)
        } else {
            pill
        }
    }
}

/// One task or subagent row, with the needs-you row's request and answers beneath it while it is selected.
struct TasksDrawerRowView: View {
    let row: Wire.TasksDrawer.Row
    let columns: TasksDrawerColumns
    let focused: Bool
    let sendAction: ViewActionHandler<TasksDrawerView.Action>?
    let requestPresentation: ApprovalKeyboardPresentation?

    @Environment(\.themeColors) private var theme

    private var stateColor: Color {
        row.state.map { theme.stateColor($0) } ?? theme.popupMutedFg
    }

    private var expanded: Bool { row.isSelected && !row.detail.isEmpty }

    private var targetVisible: Bool {
        row.approvalOffer != 0 && requestPresentation?.visibleOffer == row.approvalOffer
    }

    // Focus changes the fill, not legibility. The mark and selection edge still show the state colour.
    private var textColor: Color { theme.popupFg }
    private var secondaryColor: Color {
        row.isSelected ? textColor : TasksDrawerColors.readable(theme.popupSecondaryFg, on: theme.popupBg, fallback: textColor)
    }
    private var wordsColor: Color {
        row.isSelected ? textColor : TasksDrawerColors.readable(stateColor, on: theme.popupBg, fallback: textColor)
    }

    private var marksEdge: Bool {
        row.isSelected || row.state == .needsYou || row.state == .failed
    }

    private var baseRowFill: Color {
        if row.state == .needsYou || row.state == .failed {
            return stateColor.opacity(ListDrawerFill.tint)
        }
        return theme.popupFg.opacity(ListDrawerFill.row)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if columns.stacked {
                titleGroup
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xl) {
                    stateWords
                    age
                }
                .padding(.leading, titleInset)
                .padding(.top, Spacing.xs)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xl) {
                    titleGroup
                        .frame(width: columns.leadingWidth, alignment: .leading)
                    stateWords
                    if columns.inlineActions && columns.actionWidth > 0 {
                        HStack(spacing: Spacing.xl) {
                            if !expanded {
                                ForEach(row.actions, id: \.key) { action in
                                    actionButton(action, pill: false)
                                }
                            }
                        }
                        .frame(width: columns.actionWidth, alignment: .leading)
                    }
                    age
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    ForEach(Array(row.detail.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(Typography.font(.body, design: .monospaced))
                            .lineSpacing(ListDrawerMetrics.monoLineSpacing)
                            .foregroundStyle(textColor)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .anatomyPart("listRow.request", text: line, font: .body, monospaced: true)
                            .background {
                                if let requestPresentation, index == 0, !line.isEmpty {
                                    ApprovalKeyboardDrawProbe(state: requestPresentation, offer: row.approvalOffer,
                                                              ownsKeyboard: focused)
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                }
                .padding(.leading, titleInset)
                .padding(.top, Spacing.sm)
            }
            if (expanded || !columns.inlineActions) && !row.actions.isEmpty {
                TasksActionFlow(
                    horizontalSpacing: expanded ? ListDrawerMetrics.headerGap : Spacing.xl,
                    verticalSpacing: expanded ? Spacing.sm : Spacing.xs
                ) {
                    ForEach(row.actions, id: \.key) { action in
                        actionButton(action, pill: expanded)
                    }
                }
                .padding(.leading, titleInset)
                .padding(.top, expanded ? Spacing.md : Spacing.sm)
                .padding(.bottom, Spacing.xs)
            } else if expanded {
                Color.clear.frame(height: Spacing.xs)
            }
        }
        .padding(.horizontal, ListDrawerMetrics.sideInset)
        .padding(.vertical, Spacing.xs)
        .frame(minHeight: ListDrawerMetrics.rowHeight)
        .background {
            ZStack {
                Rectangle().fill(baseRowFill)
                if row.isSelected {
                    Rectangle().fill(TasksDrawerColors.selection(theme, focused: focused))
                }
            }
        }
        .overlay(alignment: .leading) {
            if marksEdge {
                Rectangle()
                    .fill(stateColor)
                    .frame(width: ListDrawerMetrics.selectionEdgeWidth)
                    .modifier(OptionalAnatomyPart(active: row.isSelected, name: "listRow.selection", text: row.title))
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { sendAction?(.rowAction(rowID: row.id, action: "select")) }
        .overlay {
            SecondaryClick { sendAction?(.openActMenu(rowID: row.id, offer: row.approvalOffer)) }
                .id(row.approvalOffer)
                .accessibilityHidden(true)
        }
        .accessibilityAction(named: Text("Show Actions")) {
            sendAction?(.openActMenu(rowID: row.id, offer: row.approvalOffer))
        }
        .anatomyPart("listRow")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(([row.title, row.state?.word ?? "", row.words, row.age] + row.detail).joined(separator: ", "))
        .accessibilityAddTraits(row.isSelected ? .isSelected : [])
    }

    private var titleInset: CGFloat {
        TasksDrawerMetrics.markSize + Spacing.sm
            + (row.depth > 0 ? columns.branchWidth + Spacing.sm : 0)
    }

    private var titleGroup: some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            if row.depth > 0 {
                Text(row.isLastChild ? "└─" : "├─")
                    .font(Typography.font(.body, design: .monospaced))
                    .foregroundStyle(theme.popupSecondaryFg)
                    .frame(width: columns.branchWidth)
            }
            mark
                .padding(.top, Spacing.hairline)
            Text(row.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(textColor)
                .lineLimit(row.isSelected ? nil : 1)
                .fixedSize(horizontal: false, vertical: row.isSelected)
                .help(row.title)
                .anatomyPart("listRow.title", text: row.title, font: .emphasis)
        }
    }

    private var stateWords: some View {
        Text(row.words)
            .font(Typography.font(.body))
            .foregroundStyle(wordsColor)
            .lineLimit(row.isSelected || row.state == .waiting ? nil : 1)
            .fixedSize(horizontal: false, vertical: row.isSelected || row.state == .waiting)
            .help(row.words)
            .frame(maxWidth: .infinity, alignment: .leading)
            .anatomyPart("listRow.meta", text: row.words, font: .body)
    }

    private var age: some View {
        Text(row.age)
            .font(Typography.font(.body))
            .monospacedDigit()
            .foregroundStyle(secondaryColor)
            .fixedSize()
            .frame(width: columns.ageWidth, alignment: .trailing)
            .anatomyPart("listRow.age", text: row.age, font: .body)
    }

    @ViewBuilder private var mark: some View {
        if let state = row.state {
            StateMark(state: state)
                .frame(width: TasksDrawerMetrics.markSize, height: TasksDrawerMetrics.markSize)
        } else {
            Color.clear.frame(width: TasksDrawerMetrics.markSize, height: TasksDrawerMetrics.markSize)
        }
    }

    @ViewBuilder private func actionButton(_ action: Wire.TasksDrawer.Hint, pill: Bool) -> some View {
        Button {
            sendAction?(.rowAction(rowID: row.id, action: action.key, offer: row.approvalOffer, targetVisible: targetVisible))
        } label: {
            Group {
                if pill {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
                        Text(action.label)
                            .font(Typography.font(.body))
                            .foregroundStyle(textColor)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(action.key)
                            .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                            .foregroundStyle(textColor)
                            .fixedSize()
                    }
                    .padding(.horizontal, ListDrawerMetrics.pillSide)
                    .frame(minHeight: ListDrawerMetrics.pillHeight)
                    .background(theme.popupFg.opacity(ListDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.md))
                    .contentShape(RoundedRectangle(cornerRadius: Radius.md))
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
                        Text(action.label)
                            .font(Typography.font(.body))
                            .foregroundStyle(secondaryColor)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(action.key)
                            .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                            .foregroundStyle(row.isSelected ? textColor : TasksDrawerColors.readable(theme.accent, on: theme.popupBg, fallback: textColor))
                            .fixedSize()
                    }
                    .frame(minHeight: ListDrawerMetrics.pillHeight)
                    .contentShape(Rectangle())
                }
            }
            .anatomyPart("listRow.action", text: "\(action.label) \(action.key)", font: .body)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action.label)
        // A press on a replaced request must not complete on its new button.
        .id(row.approvalOffer)
    }
}

/// Publishes the identity captured with the visible request, not a later commit.
struct ApprovalKeyboardDrawProbe: NSViewRepresentable {
    let state: ApprovalKeyboardPresentation
    let offer: UInt64?
    var ownsKeyboard = true

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.state = state
        view.offer = offer
        view.ownsKeyboard = ownsKeyboard
        view.epoch = state.keyboardPresentationEpoch
        view.needsDisplay = true
    }

    final class Probe: NSView {
        weak var state: ApprovalKeyboardPresentation?
        var offer: UInt64?
        var ownsKeyboard = true
        var epoch: UInt64 = 0

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let window, !isHiddenOrHasHiddenAncestor, visibleRect.contains(bounds) else { return }
            state?.keyboardPresentationDidDraw(offer, in: window, probe: self, epoch: epoch,
                                               ownsKeyboard: ownsKeyboard)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                needsDisplay = true
            } else {
                state?.keyboardPresentationDidDisappear(probe: self)
            }
        }

        override func viewDidHide() {
            super.viewDidHide()
            state?.keyboardPresentationDidDisappear(probe: self)
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            needsDisplay = true
        }
    }
}

/// A new offer, view or committed selection wins over a remembered local offset.
enum ListDrawerViewportKey: Equatable {
    case tasks(view: Wire.TasksDrawer.View, title: String, offset: Int, selected: String?, emptySelection: UInt8?)
    case structuredList(surface: Wire.StructuredListSurface, offer: UInt64, selected: UInt64, emptySelection: UInt8?)

    /// A different selection in the same resident list does not by itself
    /// invalidate its measured viewport. Replacing the offer or view does.
    func hasSameList(as other: Self) -> Bool {
        switch (self, other) {
        case (.tasks(.list, _, _, _, let empty), .tasks(.list, _, _, _, let otherEmpty)):
            return (empty == nil) == (otherEmpty == nil)
        case (.structuredList(let surface, let offer, _, _), .structuredList(let otherSurface, let otherOffer, _, _)):
            return surface == otherSurface && offer == otherOffer
        default:
            return false
        }
    }
}

/// A discardable native reading position, owned by the drawer state rather than
/// by a SwiftUI view that is destroyed when another drawer takes its slot.
final class ListDrawerViewport {
    private var saved: (key: ListDrawerViewportKey, offset: CGFloat)?
    private var active: (mount: UUID, key: ListDrawerViewportKey)?

    func install(mount: UUID, key: ListDrawerViewportKey, restore: Bool) -> CGFloat? {
        let previous = active
        active = (mount, key)
        if restore, saved?.key == key { return saved?.offset }
        if let previous, previous.mount == mount, previous.key.hasSameList(as: key),
           let saved, saved.key == previous.key {
            // Revealing an already-visible selection can be a geometry no-op.
            // Carry the last measured position to the new committed selection;
            // a real move will replace it when the list reports its geometry.
            self.saved = (key, saved.offset)
        } else {
            saved = nil
        }
        return nil
    }

    func record(offset: CGFloat, for key: ListDrawerViewportKey, mount: UUID) {
        guard let active, active.mount == mount,
              active.key == key || active.key.hasSameList(as: key) else { return }
        saved = (active.key, offset)
    }

    func detach(mount: UUID) {
        if active?.mount == mount { active = nil }
    }

    func reset() {
        active = nil
        saved = nil
    }
}

/// Applies the same cover/uncover behavior to every native list drawer. SwiftUI
/// owns the actual scroll geometry; the BEAM continues to own the selection.
struct RetainListDrawerViewport: ViewModifier {
    let viewport: ListDrawerViewport
    let key: ListDrawerViewportKey?
    let revealSelection: () -> Void

    @State private var position = ScrollPosition()
    @State private var mount = UUID()
    @State private var installedKey: ListDrawerViewportKey?
    @State private var restoringOffset: CGFloat?

    private struct Geometry: Equatable {
        let offset: CGFloat
        let maximum: CGFloat

        init(_ scroll: ScrollGeometry) {
            maximum = max(0, scroll.contentSize.height + scroll.contentInsets.top
                          + scroll.contentInsets.bottom - scroll.containerSize.height)
            offset = min(maximum, max(0, scroll.contentOffset.y + scroll.contentInsets.top))
        }
    }

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onChange(of: key, initial: true) { _, next in
                // The committed hidden model can reach SwiftUI before the shell
                // removes this view. It is not a new list or selection.
                guard let next else {
                    installedKey = nil
                    restoringOffset = nil
                    viewport.detach(mount: mount)
                    return
                }
                let remount = installedKey == nil
                installedKey = next
                if let saved = viewport.install(mount: mount, key: next, restore: remount) {
                    restoringOffset = saved
                    position.scrollTo(y: saved)
                } else {
                    restoringOffset = nil
                    revealSelection()
                }
            }
            .onScrollGeometryChange(for: Geometry.self) { Geometry($0) } action: { _, geometry in
                guard let key else { return }
                // A new ScrollView first lays out at the top. Do not replace its
                // saved reading position with that transient initial geometry.
                if let restoringOffset {
                    guard restoringOffset == 0 || geometry.maximum > 0,
                          abs(geometry.offset - min(restoringOffset, geometry.maximum)) <= 0.5 else { return }
                    self.restoringOffset = nil
                }
                viewport.record(offset: geometry.offset, for: key, mount: mount)
            }
            .onScrollPhaseChange { _, phase, context in
                guard let key, installedKey == key, phase == .interacting || phase == .decelerating || phase == .tracking else { return }
                // A new user gesture overrides a pending presentation restoration.
                restoringOffset = nil
                viewport.record(offset: Geometry(context.geometry).offset, for: key, mount: mount)
            }
            .onDisappear { viewport.detach(mount: mount) }
    }
}

/// Tasks-specific mark sizes; shared drawer geometry lives in `ListDrawerMetrics`.
enum TasksDrawerMetrics {
    static let markSize: CGFloat = 12
    static let countMarkSize: CGFloat = 10
}

/// Shared widths are measured once for the list, rather than right-justifying each row's state.
/// Only the goal column yields first; secondary controls move below the title at compact widths.
struct TasksDrawerColumns {
    static let bodyAttributes = textAttributes(for: NSFont.systemFont(ofSize: Typography.Step.body.rawValue))
    static let monoAttributes = textAttributes(for: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .semibold))
    static let actionKeyAttributes = textAttributes(for: NSFont.monospacedSystemFont(ofSize: Typography.Step.small.rawValue, weight: .semibold))

    let leadingWidth: CGFloat
    let branchWidth: CGFloat
    let ageWidth: CGFloat
    let actionWidth: CGFloat
    let inlineActions: Bool
    let stacked: Bool

    init(rows: [Wire.TasksDrawer.Row], width: CGFloat) {
        branchWidth = Self.measure("└─", attributes: Self.monoAttributes)
        ageWidth = rows.map { Self.measure($0.age, attributes: Self.bodyAttributes) }.max() ?? 0
        let measuredStateWidth = rows.map { Self.measure($0.words, attributes: Self.bodyAttributes) }.max() ?? 0
        let minimumStateWidth = rows.map { Self.measure($0.state?.word ?? "", attributes: Self.bodyAttributes) }.max() ?? 0
        var actionWidth: CGFloat = 0
        for row in rows where !row.isSelected || row.detail.isEmpty {
            var width: CGFloat = 0
            for hint in row.actions {
                if width > 0 { width += Spacing.xl }
                width += Self.measure(hint.label, attributes: Self.bodyAttributes)
                width += Spacing.md
                width += Self.measure(hint.key, attributes: Self.actionKeyAttributes)
            }
            actionWidth = max(actionWidth, width)
        }
        let bodyWidth = max(0, width - 2 * ListDrawerMetrics.sideInset)
        let markInset = TasksDrawerMetrics.markSize + Spacing.sm
            + (rows.contains(where: { $0.depth > 0 }) ? branchWidth + Spacing.sm : 0)
        let minimumLeading = markInset + Typography.Step.emphasis.rawValue * 3
        let trailingWidth = ageWidth + 2 * Spacing.xl
        let idealLeading = max(minimumLeading, bodyWidth * 0.32)
        // A long provider message can use the remaining state column, not the goal's share.
        let stateWidth = min(measuredStateWidth, max(minimumStateWidth, bodyWidth - idealLeading - trailingWidth))
        let actionSpace = actionWidth > 0 ? actionWidth + Spacing.xl : 0
        let needsStack = bodyWidth < minimumLeading + minimumStateWidth + trailingWidth
        stacked = needsStack
        let canInline = !needsStack && bodyWidth >= idealLeading + stateWidth + trailingWidth + actionSpace
        inlineActions = canInline
        let reserved = stateWidth + trailingWidth + (canInline ? actionSpace : 0)
        self.actionWidth = canInline ? actionWidth : 0
        leadingWidth = max(minimumLeading, min(idealLeading, bodyWidth - reserved))
    }

    private static func textAttributes(for font: NSFont) -> CFDictionary {
        // Use an immutable single-entry CoreText attribute dictionary cached per font instead of bridging a fresh Swift dictionary through NSStringDrawing on each layout pass.
        NSDictionary(object: font as CTFont, forKey: kCTFontAttributeName as NSString) as CFDictionary
    }

    static func measure(_ text: String, attributes: CFDictionary) -> CGFloat {
        // Measure single-line width directly with CoreText instead of NSStringDrawing/UIFoundation.
        guard !text.isEmpty,
              let fullAttributed = CFAttributedStringCreate(nil, text as CFString, attributes)
        else { return 0 }
        let typesetter = CTTypesetterCreateWithAttributedString(fullAttributed)
        // Preserve break kind: LF/CR/CRLF/PS start a new paragraph; FF/NEL/LS break the line inside the same paragraph; VT stays on the line.
        var lines: [(utf16Range: CFRange, paragraph: Int)] = []
        var paragraphBounds: [(start: String.Index, end: String.Index)] = []
        var lineStart = text.startIndex
        var paraStart = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch.isNewline && ch != "\u{000B}" {
                let next = text.index(after: index)
                let isParagraphBreak = (ch == "\n" || ch == "\r" || ch == "\r\n" || ch == "\u{2029}")
                let loc = lineStart.utf16Offset(in: text)
                let len = index.utf16Offset(in: text) - loc
                lines.append((CFRange(location: loc, length: len), paragraphBounds.count))
                if isParagraphBreak {
                    paragraphBounds.append((paraStart, index))
                    paraStart = next
                }
                lineStart = next
                index = next
            } else {
                index = text.index(after: index)
            }
        }
        let finalLoc = lineStart.utf16Offset(in: text)
        let finalLen = text.utf16.count - finalLoc
        lines.append((CFRange(location: finalLoc, length: finalLen), paragraphBounds.count))
        paragraphBounds.append((paraStart, text.endIndex))

        let rtlParagraphs = paragraphBounds.map { paragraphIsRTL(text[$0.start..<$0.end], attributes: attributes) }
        let lastIndex = lines.count - 1
        return lines.enumerated().reduce(0) { widest, item in
            let entry = item.element
            guard entry.utf16Range.length > 0 else { return widest }
            let line = CTTypesetterCreateLine(typesetter, entry.utf16Range)
            var width = CTLineGetTypographicBounds(line, nil, nil, nil)
            // NSString.size excludes trailing whitespace on the last line of a multiline string, on a single RTL paragraph, and when the following line is non-empty in an RTL paragraph.
            let trimTrailing: Bool
            if item.offset == lastIndex {
                trimTrailing = lines.count > 1 || rtlParagraphs[entry.paragraph]
            } else {
                let nextEntry = lines[item.offset + 1]
                trimTrailing = nextEntry.utf16Range.length > 0 && rtlParagraphs[nextEntry.paragraph]
            }
            if trimTrailing {
                width -= CTLineGetTrailingWhitespaceWidth(line)
            }
            return max(widest, ceil(max(0, width)))
        }
    }

    private static func paragraphIsRTL(_ paragraph: Substring, attributes: CFDictionary) -> Bool {
        // Under UBA L1, a trailing space takes the paragraph's resolved base embedding level even when preceded by invisible marks (U+200F) or directional overrides (U+202E...U+202C).
        guard !paragraph.isEmpty else { return false }
        let probe = String(paragraph) + " "
        let probeSpaceIndex = probe.utf16.count - 1
        guard let attributed = CFAttributedStringCreate(nil, probe as CFString, attributes) else { return false }
        let line = CTLineCreateWithAttributedString(attributed)
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return false }
        for run in runs {
            let range = CTRunGetStringRange(run)
            if probeSpaceIndex >= range.location && probeSpaceIndex < range.location + range.length {
                return CTRunGetStatus(run).contains(.rightToLeft)
            }
        }
        return false
    }
}

/// Keep each offered control whole, wrapping between controls as the drawer narrows.
struct TasksActionFlow: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .greatestFiniteMagnitude
        return arrange(width: width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, arrangement.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = ideal.width <= width ? ideal
                : subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + horizontalSpacing + size.width > width {
                y += lineHeight + verticalSpacing
                x = 0
                lineHeight = 0
            }
            if x > 0 { x += horizontalSpacing }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width
            usedWidth = max(usedWidth, x)
            lineHeight = max(lineHeight, size.height)
        }
        return (CGSize(width: usedWidth, height: y + lineHeight), frames)
    }
}

/// The state mark keeps its semantic ink; state words can use primary ink when that role is too faint
/// for small text on the raised surface (especially in light themes).
enum TasksDrawerColors {
    static func selection(_ theme: ThemeColors, focused: Bool) -> Color {
        (theme.roleColors[.focus] ?? theme.accent).opacity(focused ? 0.12 : 0.06)
    }

    static func readable(_ preferred: Color, on background: Color, fallback: Color) -> Color {
        contrast(preferred, background) >= 4.5 ? preferred : fallback
    }

    static func contrast(_ foreground: Color, _ background: Color) -> Double {
        guard let fg = NSColor(foreground).usingColorSpace(.sRGB),
              let bg = NSColor(background).usingColorSpace(.sRGB) else { return 0 }
        func linear(_ component: CGFloat) -> Double {
            let channel = Double(component)
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        func luminance(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> Double {
            0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        let a = fg.alphaComponent
        let f = luminance(fg.redComponent * a + bg.redComponent * (1 - a),
                          fg.greenComponent * a + bg.greenComponent * (1 - a),
                          fg.blueComponent * a + bg.blueComponent * (1 - a))
        let b = luminance(bg.redComponent, bg.greenComponent, bg.blueComponent)
        return (max(f, b) + 0.05) / (min(f, b) + 0.05)
    }
}
