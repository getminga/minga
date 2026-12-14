import AppKit
import MingaProtocol
import SwiftUI

/// Native Review panel. Its body is a projection of the committed window row store;
/// no SwiftUI vertical ScrollView, local selection, or locally toggled disclosure state.
public struct TaskReviewPaneView: View {
    public enum Action: Equatable, Sendable {
        case intent(windowID: UInt16, generation: UInt64, offer: UInt64, intent: Wire.TaskReviewIntent)
        case scroll(windowID: UInt16, rows: Int16)
        case executeCommand(name: String)
    }

    let pane: TaskReviewPane
    let state: TaskReviewPaneState
    let focused: Bool
    let theme: ThemeColors
    let sendAction: ViewActionHandler<Action>?

    @State private var measuredPinnedHeight: CGFloat?

    public init(pane: TaskReviewPane, state: TaskReviewPaneState, focused: Bool,
                theme: ThemeColors, sendAction: ViewActionHandler<Action>?) {
        self.pane = pane; self.state = state; self.focused = focused
        self.theme = theme; self.sendAction = sendAction
    }

    private var document: Wire.TaskReviewDocument { pane.document }
    private var columnWidth: CGFloat {
        ("M" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)]).width
    }

    public var body: some View {
        GeometryReader { geo in
            let headerNode = document.pinned.first { $0.kind == .header }
            let actionRows = document.pinned.filter { $0.kind == .actions }
            let taskNode = document.pinned.first { $0.kind == .task }
                ?? document.nodes.values.first { $0.kind == .task }
            let summaryNode = document.pinned.first { $0.kind == .summary }
                ?? document.nodes.values.first { $0.kind == .summary }
            let summaryData = ReviewSummaryData(taskNode: taskNode, summaryNode: summaryNode)
            let isEmptyReview = document.nodes.values.contains { $0.kind == .emptyAction }
            let decisionActions = resolveDecisionActions(in: actionRows)
            let showSummaryCard = summaryData != nil && !isEmptyReview
            let showPillBar = showSummaryCard || !decisionActions.isEmpty
            let fallbackPinned = PaneHeaderMetrics.height + (showPillBar ? TaskReviewMetrics.estimatedPinnedHeight : 0)
            let pinnedHeight = measuredPinnedHeight ?? fallbackPinned
            let fit = TaskReviewFit(size: geo.size, pinnedHeight: pinnedHeight, columnWidth: columnWidth)
            let rows = pane.bodyRows(capacity: Int(fit.rows))
            let selectionVisible = rows.contains { $0.node.line == document.selectedLine }
            let segments = groupBodyRows(rows)

            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    headerRail(
                        headerNode: headerNode,
                        actionRows: actionRows,
                        summaryData: summaryData,
                        isEmptyReview: isEmptyReview
                    )

                    if showSummaryCard, let summaryData {
                        taskSummaryCard(summaryData)
                            .padding(.horizontal, TaskReviewMetrics.cardOuterMarginH)
                            .padding(.top, TaskReviewMetrics.cardOuterMarginTop)
                    }

                    if showPillBar {
                        decisionPillBar(
                            decisionActions: decisionActions,
                            selectionVisible: selectionVisible,
                            allSettled: summaryData?.allSettled == true
                        )
                        .padding(.horizontal, TaskReviewMetrics.cardOuterMarginH)
                        .padding(.top, TaskReviewMetrics.pillGap)
                        .padding(.bottom, TaskReviewMetrics.pillBarMarginBottom)

                        Rectangle()
                            .fill(theme.roleColor(.border).opacity(PaneHeaderMetrics.unfocusedHairlineOpacity))
                            .frame(height: PaneHeaderMetrics.hairlineHeight)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newHeight in
                    if measuredPinnedHeight != newHeight {
                        measuredPinnedHeight = newHeight
                    }
                }

                ForEach(segments) { segment in
                    switch segment {
                    case .row(let bodyRow):
                        if bodyRow.node.kind == .space {
                            Rectangle()
                                .fill(theme.roleColor(.border).opacity(PaneHeaderMetrics.unfocusedHairlineOpacity))
                                .frame(height: PaneHeaderMetrics.hairlineHeight)
                                .padding(.horizontal, TaskReviewMetrics.headerPaddingH)
                                .padding(.vertical, Spacing.sm)
                        } else if bodyRow.node.kind == .hint {
                            let hintText = bodyRow.node.fields.map(\.text).joined().trimmingCharacters(in: .whitespaces)
                            Text(hintText)
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.roleColor(.textMuted))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, TaskReviewMetrics.headerPaddingH)
                                .padding(.top, TaskReviewMetrics.cardOuterMarginTop)
                        } else {
                            row(bodyRow.node, bodyRow: bodyRow, selectionVisible: selectionVisible)
                                .background {
                                    if document.selectedLine == bodyRow.node.line,
                                       let presentation = state.presentation(for: pane.id) {
                                        ApprovalKeyboardDrawProbe(state: presentation.selection, offer: document.offer, ownsKeyboard: focused)
                                            .id(ReviewDrawIdentity(generation: document.generation, offer: document.offer))
                                            .allowsHitTesting(false)
                                    }
                                }
                        }

                    case .diffBlock(_, let diffRows):
                        inlineDiffBox(diffRows, availableWidth: max(0, geo.size.width - TaskReviewMetrics.cardOuterMarginH * 2))
                            .padding(.horizontal, TaskReviewMetrics.cardOuterMarginH)
                            .padding(.vertical, Spacing.hairline)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(theme.roleColor(.surface))
            .overlay {
                ReviewWheelCapture { rows in sendAction?(.scroll(windowID: pane.id, rows: rows)) }
                    .accessibilityHidden(true)
            }
            .onChange(of: FitIdentity(generation: document.generation, fit: fit), initial: true) { _, value in
                if value.fit.rows > 0, value.fit.columns > 0 {
                    sendAction?(.intent(windowID: pane.id, generation: value.generation, offer: 0,
                                        intent: .fit(columns: value.fit.columns, rows: value.fit.rows)))
                }
            }
        }
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review")
        .accessibilityIdentifier("review-pane-\(pane.id)")
        .anatomyPart("review.pane")
    }

    // MARK: - 32 pt Header Rail

    private func headerRail(
        headerNode: Wire.TaskReview.Node?,
        actionRows: [Wire.TaskReview.Node],
        summaryData: ReviewSummaryData?,
        isEmptyReview: Bool
    ) -> some View {
        let closeMatch = findAction(key: "q", in: actionRows)
        let goalSuffix = headerGoalSuffix(headerNode)

        return ZStack(alignment: .leading) {
            railBackground
                .allowsHitTesting(false)

            HStack(spacing: PaneHeaderMetrics.iconToTitleGap) {
                Image(systemName: "checkmark.square")
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(focused ? theme.roleColor(.minga) : theme.roleColor(.textMuted))
                    .frame(width: PaneHeaderMetrics.iconSize, height: PaneHeaderMetrics.iconSize)
                    .anatomyPart("pane.header.icon")

                Text("Review")
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(focused ? theme.roleColor(.text) : theme.roleColor(.text).opacity(PaneHeaderMetrics.unfocusedReviewOpacity))
                    .lineLimit(1)
                    .anatomyPart("pane.header.title", text: "Review", font: .emphasis)

                if let goalSuffix {
                    Text(goalSuffix)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: Spacing.xs)

                HStack(spacing: TaskReviewMetrics.pillGap) {
                    if !isEmptyReview {
                        overflowMenu(pendingCount: summaryData?.pendingCount ?? 0)
                    }
                    closeHeaderPill(closeMatch: closeMatch)
                }
            }
            .padding(.horizontal, TaskReviewMetrics.headerPaddingH)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: PaneHeaderMetrics.height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture {
            if !focused {
                sendAction?(.executeCommand(name: "task_review_focus"))
            }
        }
        .anatomyPart("pane.header")
        .anatomyPart("review.header")
    }

    @ViewBuilder
    private var railBackground: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                if focused {
                    theme.roleColor(.surface)
                    theme.roleColor(.surfaceBar).opacity(PaneHeaderMetrics.focusedSurfaceBarTintOpacity)
                } else {
                    theme.roleColor(.surfaceBar)
                }
            }

            Rectangle()
                .fill(theme.roleColor(.border).opacity(PaneHeaderMetrics.unfocusedHairlineOpacity))
                .frame(height: PaneHeaderMetrics.hairlineHeight)

            if focused {
                Rectangle()
                    .fill(theme.roleColor(.minga))
                    .frame(height: PaneHeaderMetrics.focusUnderlineHeight)
            }
        }
    }

    private func overflowMenu(pendingCount: Int) -> some View {
        Menu {
            Button("Expand all files") {
                sendAction?(.executeCommand(name: "task_review_expand_all"))
            }
            Button("Collapse settled") {
                sendAction?(.executeCommand(name: "task_review_collapse_settled"))
            }
            Button("Open source session") {
                sendAction?(.executeCommand(name: "task_review_conversation"))
            }
            Divider()
            Button("Reject remaining (\(pendingCount))", role: .destructive) {
                sendAction?(.executeCommand(name: "task_review_reject_all"))
            }
            .disabled(pendingCount == 0)
        } label: {
            Image(systemName: "ellipsis")
                .font(Typography.font(.body, weight: .medium))
                .foregroundStyle(theme.roleColor(.textMuted))
                .frame(width: TaskReviewMetrics.overflowButtonSize, height: TaskReviewMetrics.overflowButtonSize)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: TaskReviewMetrics.overflowButtonSize, height: TaskReviewMetrics.overflowButtonSize)
        .accessibilityLabel("More Review actions")
        .id(document.offer)
    }

    private func closeHeaderPill(closeMatch: ActionMatch?) -> some View {
        Button {
            if let closeMatch {
                press(closeMatch.node, index: closeMatch.keyIndex)
            } else {
                sendAction?(.executeCommand(name: "task_review_close"))
            }
        } label: {
            HStack(spacing: Spacing.xs) {
                Text("Close")
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                ReviewKeycapView(text: "q", theme: theme)
                    .anatomyPart("review.hintKey", text: "q", font: .caption)
            }
            .padding(.horizontal, TaskReviewMetrics.pillPaddingH)
            .frame(height: TaskReviewMetrics.overflowButtonSize)
            .background(theme.roleColor(.surface).opacity(0.85), in: RoundedRectangle(cornerRadius: TaskReviewMetrics.diffContainerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: TaskReviewMetrics.diffContainerRadius)
                    .strokeBorder(theme.roleColor(.border).opacity(0.45), lineWidth: Spacing.pixel)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close")
        .accessibilityHint("q")
    }

    private func headerGoalSuffix(_ headerNode: Wire.TaskReview.Node?) -> String? {
        guard let headerNode else { return nil }
        for field in headerNode.fields where field.role == .title {
            if field.text != "*minga-review*" && !field.text.isEmpty {
                return field.text
            }
        }
        return nil
    }

    // MARK: - Task Summary Card

    private func taskSummaryCard(_ data: ReviewSummaryData) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(spacing: Spacing.xs) {
                kickerLabel(for: data)
                Spacer(minLength: Spacing.sm)
                if !data.metaSummary.isEmpty {
                    Text(data.metaSummary)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                }
            }

            if !data.title.isEmpty {
                Text(data.title)
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.text))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .anatomyPart("review.taskTitle", text: data.title, font: .emphasis)
            }

            if data.total > 0 || data.addedText != nil || data.removedText != nil {
                HStack(spacing: Spacing.xs) {
                    if data.total > 0 {
                        Text("\(data.decided) of \(data.total) decided")
                            .font(Typography.font(.small, weight: .semibold))
                            .foregroundStyle(theme.roleColor(.text))
                            .lineLimit(1)
                        Text("(\(data.kept) kept · \(data.rejected) rejected)")
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .lineLimit(1)
                    }
                    Spacer(minLength: Spacing.xs)
                    HStack(spacing: Spacing.xs) {
                        if let added = data.addedText {
                            Text(added)
                                .font(Typography.font(.small, weight: .medium, design: .monospaced))
                                .foregroundStyle(theme.roleColor(.done))
                        }
                        if let removed = data.removedText {
                            Text(removed)
                                .font(Typography.font(.small, weight: .medium, design: .monospaced))
                                .foregroundStyle(theme.roleColor(.failure))
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }

            if data.total > 0 {
                segmentedProgressBar(kept: data.kept, rejected: data.rejected, total: data.total)
            }
        }
        .padding(.horizontal, TaskReviewMetrics.cardPaddingH)
        .padding(.vertical, TaskReviewMetrics.cardPaddingV)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surfaceBar).opacity(0.85), in: RoundedRectangle(cornerRadius: TaskReviewMetrics.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: TaskReviewMetrics.cardRadius)
                .strokeBorder(theme.roleColor(.border).opacity(0.4), lineWidth: Spacing.pixel)
        }
    }

    @ViewBuilder
    private func kickerLabel(for data: ReviewSummaryData) -> some View {
        if data.allSettled {
            let label = data.celebrationWord.flatMap { $0.isEmpty ? nil : "\($0) · All changes reviewed" }
                ?? "All changes reviewed"
            HStack(spacing: Spacing.xs) {
                Image(systemName: "checkmark.circle.fill")
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.done))
                Text(label)
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.done))
                    .lineLimit(1)
            }
        } else if let state = data.state, state != .done {
            HStack(spacing: Spacing.xs) {
                StateMark(state: state)
                    .frame(width: Spacing.md, height: Spacing.md)
                    .anatomyPart("review.taskMark")
                Text(state.word)
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.stateColor(state))
                    .lineLimit(1)
            }
        } else {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "checkmark.circle.fill")
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.done))
                    .anatomyPart("review.taskMark")
                Text("Completed task")
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.done))
                    .lineLimit(1)
            }
        }
    }

    private func segmentedProgressBar(kept: Int, rejected: Int, total: Int) -> some View {
        GeometryReader { barGeo in
            let safeTotal = max(total, 1)
            let keptWidth = barGeo.size.width * CGFloat(kept) / CGFloat(safeTotal)
            let rejectedWidth = barGeo.size.width * CGFloat(rejected) / CGFloat(safeTotal)
            ZStack(alignment: .leading) {
                Capsule().fill(theme.roleColor(.border).opacity(0.35))
                HStack(spacing: Spacing.pixel) {
                    if kept > 0 {
                        Rectangle()
                            .fill(theme.roleColor(.done))
                            .frame(width: max(Spacing.hairline, keptWidth))
                    }
                    if rejected > 0 {
                        Rectangle()
                            .fill(theme.roleColor(.failure).opacity(0.75))
                            .frame(width: max(Spacing.hairline, rejectedWidth))
                    }
                    Spacer(minLength: 0)
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: TaskReviewMetrics.progressBarHeight)
    }

    // MARK: - Pinned Decision Pill Bar

    private struct ActionMatch {
        let node: Wire.TaskReview.Node
        let keyIndex: Int
        let keyField: Wire.TaskReview.Field
        let labelField: Wire.TaskReview.Field?
    }

    private struct DecisionPillItem: Identifiable {
        let key: String
        let fallbackLabel: String
        let match: ActionMatch?
        var id: String { key }
    }

    private func resolveDecisionActions(in actionRows: [Wire.TaskReview.Node]) -> [DecisionPillItem] {
        let specs: [(String, String)] = [("y", "Keep"), ("n", "Reject"), ("=", "Diff"), ("Y", "Keep all")]
        let resolved = specs.map { key, label in
            DecisionPillItem(key: key, fallbackLabel: label, match: findAction(key: key, in: actionRows))
        }
        return resolved.contains(where: { $0.match != nil }) ? resolved : []
    }

    private func findAction(key: String, in actionRows: [Wire.TaskReview.Node]) -> ActionMatch? {
        for node in actionRows {
            for index in actionKeys(node) {
                let field = node.fields[index]
                if field.text == key {
                    return ActionMatch(node: node, keyIndex: index, keyField: field,
                                       labelField: actionLabel(node, keyIndex: index))
                }
            }
        }
        return nil
    }

    private func decisionPillBar(
        decisionActions: [DecisionPillItem],
        selectionVisible: Bool,
        allSettled: Bool
    ) -> some View {
        let items: [DecisionPillItem] = decisionActions.isEmpty
            ? [("y", "Keep"), ("n", "Reject"), ("=", "Diff"), ("Y", "Keep all")].map {
                DecisionPillItem(key: $0.0, fallbackLabel: $0.1, match: nil)
            }
            : decisionActions

        return TasksActionFlow(horizontalSpacing: TaskReviewMetrics.pillGap, verticalSpacing: TaskReviewMetrics.pillGap) {
            ForEach(items) { item in
                decisionPill(item, selectionVisible: selectionVisible, allSettled: allSettled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func decisionPill(
        _ item: DecisionPillItem,
        selectionVisible: Bool,
        allSettled: Bool
    ) -> some View {
        let pill = decisionPillButton(item, selectionVisible: selectionVisible, allSettled: allSettled)
        if let match = item.match {
            let node = match.node
            let index = match.keyIndex
            pill
                .id(ReviewActionIdentity(generation: document.generation, offer: document.offer, node: node.id, index: index))
        } else {
            pill
        }
    }

    private func decisionPillButton(
        _ item: DecisionPillItem,
        selectionVisible: Bool,
        allSettled: Bool
    ) -> some View {
        let enabled = !allSettled && item.match.map { available($0.keyField, selectionVisible: selectionVisible) } == true
        let rawLabel = item.match?.labelField?.text ?? item.fallbackLabel
        let displayLabel = rawLabel.trimmingCharacters(in: .whitespaces)
        let isDiffActive = item.key == "=" && displayLabel == "Hide diff"
        let isKeepHighlight = item.key == "y" && enabled

        let fillColor: Color = if isKeepHighlight {
            theme.roleColor(.done).opacity(0.14)
        } else if isDiffActive && enabled {
            theme.roleColor(.minga).opacity(0.16)
        } else {
            theme.roleColor(.surface)
        }

        let strokeColor: Color = if isKeepHighlight {
            theme.roleColor(.done).opacity(0.35)
        } else if isDiffActive && enabled {
            theme.roleColor(.minga).opacity(0.45)
        } else {
            theme.roleColor(.border).opacity(0.45)
        }

        let labelColor: Color = if isKeepHighlight {
            theme.roleColor(.done)
        } else if isDiffActive && enabled {
            theme.roleColor(.minga)
        } else {
            theme.roleColor(.text)
        }

        return Button {
            if let match = item.match {
                press(match.node, index: match.keyIndex)
            }
        } label: {
            HStack(spacing: Spacing.xs) {
                Text(displayLabel)
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(labelColor)
                    .lineLimit(1)
                    .anatomyPart("review.hintLabel", text: rawLabel, font: .body)

                ReviewKeycapView(text: item.key, theme: theme)
                    .anatomyPart("review.hintKey", text: item.key, font: .caption)
            }
            .padding(.horizontal, TaskReviewMetrics.pillPaddingH)
            .frame(height: TaskReviewMetrics.pillHeight)
            .background(fillColor, in: RoundedRectangle(cornerRadius: TaskReviewMetrics.diffContainerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: TaskReviewMetrics.diffContainerRadius)
                    .strokeBorder(strokeColor, lineWidth: Spacing.pixel)
            }
            .opacity(enabled ? 1 : 0.55)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(displayLabel)
        .accessibilityHint(item.key)
        .background {
            if let match = item.match, match.keyField.isReviewBulkDecision,
               let presentation = state.presentation(for: pane.id) {
                ApprovalKeyboardDrawProbe(state: presentation.header, offer: document.offer, ownsKeyboard: focused)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Body Grouping & Diff Container

    private enum BodySegment: Identifiable {
        case row(TaskReviewBodyRow)
        case diffBlock(id: String, rows: [TaskReviewBodyRow])

        var id: String {
            switch self {
            case .row(let row): row.id
            case .diffBlock(let id, _): "diff:\(id)"
            }
        }
    }

    private func groupBodyRows(_ rows: [TaskReviewBodyRow]) -> [BodySegment] {
        var result: [BodySegment] = []
        var pendingDiffs: [TaskReviewBodyRow] = []

        func flushDiffs() {
            guard let first = pendingDiffs.first else { return }
            result.append(.diffBlock(id: first.id, rows: pendingDiffs))
            pendingDiffs.removeAll(keepingCapacity: true)
        }

        for row in rows {
            if row.node.kind == .diff {
                pendingDiffs.append(row)
            } else {
                flushDiffs()
                result.append(.row(row))
            }
        }
        flushDiffs()
        return result
    }

    private func inlineDiffBox(_ diffRows: [TaskReviewBodyRow], availableWidth: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(diffRows) { diffRow in
                    diffLineRow(diffRow)
                }
            }
            .frame(minWidth: availableWidth, alignment: .leading)
            .padding(.top, Spacing.hairline)
            .padding(.bottom, Spacing.sm)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: TaskReviewMetrics.diffContainerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: TaskReviewMetrics.diffContainerRadius)
                .strokeBorder(theme.roleColor(.border).opacity(PaneHeaderMetrics.unfocusedHairlineOpacity), lineWidth: Spacing.pixel)
        }
    }

    private func diffLineRow(_ bodyRow: TaskReviewBodyRow) -> some View {
        let node = bodyRow.node
        let signField = node.fields.first { $0.role == .added || $0.role == .removed }
        let codeFields = node.fields.indices.filter { index in
            let field = node.fields[index]
            return !(field.role == .plain && field.text.allSatisfy(\.isWhitespace))
        }

        let rowFill: Color = if let signField {
            ink(signField).opacity(0.11)
        } else if node.fields.contains(where: { $0.role == .hunk }) {
            theme.roleColor(.minga).opacity(0.06)
        } else {
            .clear
        }

        return HStack(spacing: Spacing.xs) {
            ForEach(codeFields, id: \.self) { index in
                let field = node.fields[index]
                Text(attributed(field, bodyRow: bodyRow))
                    .font(Typography.font(.small, weight: field.role == .hunk ? .medium : .regular, design: .monospaced))
                    .foregroundStyle(ink(field))
                    .fixedSize(horizontal: true, vertical: false)
                    .anatomyPart(part(field, node: node), text: field.text, font: .small)
            }
        }
        .padding(.horizontal, Spacing.md)
        .frame(height: TaskReviewMetrics.diffLineHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowFill)
        .accessibilityElement(children: .contain)
        .anatomyPart("listRow")
        .anatomyPart("review.row")
    }

    // MARK: - Body Rows

    private struct FitIdentity: Equatable {
        let generation: UInt64
        let fit: TaskReviewFit
    }

    /// A newly committed offer needs a new actual draw, even when its selected row occupies the same place.
    private struct ReviewDrawIdentity: Hashable {
        let generation: UInt64
        let offer: UInt64
    }

    private func row(_ node: Wire.TaskReview.Node, bodyRow: TaskReviewBodyRow?, selectionVisible: Bool) -> some View {
        let selectedFile = node.kind == .file && pane.selectedFileID == node.id
        let selectedChange = node.kind == .change && document.selectedLine == node.line
        let selectedEmptyAction = node.kind == .emptyAction && bodyRow.map {
            pane.cursorViewportRow == $0.viewportRow
        } == true
        let isSettledFile = node.kind == .file && !node.expandable
        let fields = visibleFieldIndices(in: node, settledFile: isSettledFile)
        let pathIndex = fields.firstIndex { node.fields[$0].role == .file }
        let trailingStart = fields.indices.first { index in
            if node.kind == .file, let pathIndex {
                return index > pathIndex && trailing(node.fields[fields[index]], in: node)
            }
            return false
        } ?? fields.endIndex

        return HStack(spacing: Spacing.sm) {
            if node.kind == .change {
                Circle()
                    .fill(theme.roleColor(.minga))
                    .frame(width: TaskReviewMetrics.pendingDotSize, height: TaskReviewMetrics.pendingDotSize)
                    .accessibilityHidden(true)
            }

            ForEach(fields[..<trailingStart], id: \.self) { index in
                fieldView(node, index: index, bodyRow: bodyRow, selectionVisible: selectionVisible)
            }

            Spacer(minLength: Spacing.xs)

            HStack(spacing: Spacing.xs) {
                if node.kind == .section, let countLabel = sectionFileCountLabel(for: node) {
                    Text(countLabel)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                }
                if node.kind == .file && node.newFile {
                    fileStatusBadge("new", color: theme.roleColor(.done))
                }
                ForEach(fields[trailingStart...], id: \.self) { index in
                    fieldView(node, index: index, bodyRow: bodyRow, selectionVisible: selectionVisible, settledFile: isSettledFile)
                }
                if selectedChange {
                    Text("current")
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(theme.roleColor(.minga))
                        .anatomyPart("review.current", text: "current", font: .small)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.leading, rowLeadingPadding(for: node.kind))
        .padding(.trailing, Spacing.xl)
        .frame(height: TaskReviewFit.rowPitch)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if selectedFile || selectedEmptyAction || selectedChange {
                RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(theme.roleColor(.mingaShade).opacity(focused ? 1 : 0.5))
                    .padding(.horizontal, Spacing.md)
                    .anatomyPart("review.emptySelection", enabled: selectedEmptyAction)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selectedFile || selectedChange || selectedEmptyAction ? .isSelected : [])
        .anatomyPart("listRow")
        .anatomyPart("review.row")
    }

    private func sectionFileCountLabel(for node: Wire.TaskReview.Node) -> String? {
        let count = document.nodes.values.filter { $0.parentID == node.id && $0.kind == .file }.count
        if count > 0 {
            return count == 1 ? "1 file" : "\(count) files"
        }
        if let meta = node.fields.first(where: { $0.role == .meta })?.text {
            let trimmed = meta.replacingOccurrences(of: " / ", with: "").trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private func visibleFieldIndices(in node: Wire.TaskReview.Node, settledFile: Bool) -> [Int] {
        node.fields.indices.filter { index in
            let field = node.fields[index]
            if field.role == .plain && field.text.allSatisfy(\.isWhitespace) { return false }
            if node.kind == .section && field.role == .meta { return false }
            if node.kind == .change && field.role == .connector { return false }
            if node.kind == .emptyAction && (field.role == .action || field.role == .primaryAction) { return false }
            if settledFile && isSettledStatusText(field.text) { return false }
            return true
        }
    }

    private func isSettledStatusText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed == "kept" || trimmed == "rejected" { return true }
        return trimmed.hasSuffix(" kept") || trimmed.hasSuffix(" rejected")
    }

    private func fileStatusBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(Typography.font(.caption, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.pixel)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: Radius.sm))
    }

    private func trailing(_ field: Wire.TaskReview.Field, in node: Wire.TaskReview.Node) -> Bool {
        guard node.kind == .file else { return false }
        switch field.role {
        case .meta, .addition, .removal: return true
        default: return false
        }
    }

    @ViewBuilder
    private func fieldView(
        _ node: Wire.TaskReview.Node,
        index: Int,
        bodyRow: TaskReviewBodyRow?,
        selectionVisible: Bool,
        settledFile: Bool = false
    ) -> some View {
        let field = node.fields[index]
        let disclosure = node.kind == .file && field.role == .file ? node.fields.firstIndex { $0.action == 2 } : nil
        let actionIndex = field.action != 0 ? index : disclosure

        if let actionIndex {
            Button { press(node, index: actionIndex) } label: {
                HStack(spacing: Spacing.xs) {
                    fieldLabel(node, index: index, bodyRow: bodyRow, settledFile: settledFile)
                    if node.kind == .emptyAction, isKey(field.role),
                       let labelIndex = actionLabelIndex(node, keyIndex: index) {
                        fieldLabel(node, index: labelIndex, bodyRow: bodyRow, settledFile: settledFile)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!available(node.fields[actionIndex], selectionVisible: selectionVisible))
            .accessibilityLabel(field.action == 2
                ? "\(document.closedGroups.contains(node.line) ? "Expand" : "Collapse") \(node.fields.first { $0.role == .file }?.text ?? "")"
                : (node.kind == .emptyAction ? actionLabel(node, keyIndex: index)?.text.trimmingCharacters(in: .whitespaces) ?? field.text : field.text))
            .accessibilityIdentifier("review-field-\(node.id)-\(index)")
            .id(ReviewActionIdentity(generation: document.generation, offer: document.offer, node: node.id, index: index))
        } else {
            fieldLabel(node, index: index, bodyRow: bodyRow, settledFile: settledFile)
        }
    }

    /// Scope tracking to the semantic action control, never to the Review pane.
    /// A replacement offer or document must cancel an outstanding mouse-down.
    private struct ReviewActionIdentity: Hashable {
        let generation: UInt64
        let offer: UInt64
        let node: String
        let index: Int
    }

    @ViewBuilder
    private func fieldLabel(
        _ node: Wire.TaskReview.Node,
        index: Int,
        bodyRow: TaskReviewBodyRow?,
        settledFile: Bool = false
    ) -> some View {
        let field = node.fields[index]
        if field.action == 2 {
            Image(systemName: document.closedGroups.contains(node.line) ? "chevron.right" : "chevron.down")
                .font(Typography.font(.symbol, weight: .semibold))
                .foregroundStyle(theme.roleColor(.textMuted))
                .frame(width: Spacing.lg)
                .anatomyPart("review.disclosure")
        } else if node.kind == .section && node.expandable {
            Button {
                pressSectionToggle(node)
            } label: {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: document.closedGroups.contains(node.line) ? "chevron.right" : "chevron.down")
                        .font(Typography.font(.symbol, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .anatomyPart("review.disclosure")
                    Text(attributed(field, bodyRow: bodyRow))
                        .font(Typography.font(.small, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                        .anatomyPart(part(field, node: node), text: field.text, font: .small)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else if node.kind == .file && field.role == .connector {
            settledFileMark(node: node, field: field)
        } else if node.kind == .file && field.role == .addition && field.text == "✓ " {
            Image(systemName: "checkmark")
                .font(Typography.font(.small, weight: .semibold))
                .foregroundStyle(theme.roleColor(.done))
                .frame(width: Spacing.lg)
        } else if node.kind == .file && field.role == .file {
            MiddleTruncatedPathView(
                path: field.text,
                font: Typography.font(.emphasis, weight: .semibold, design: .monospaced),
                dirColor: theme.roleColor(node.expandable ? .text : .textMuted),
                leafColor: theme.roleColor(node.expandable ? .text : .textMuted)
            )
            .anatomyPart("review.path", text: field.text, font: .emphasis)
        } else if settledFile && field.role == .meta {
            let trimmed = field.text.trimmingCharacters(in: .whitespaces)
            let cleaned = trimmed == "new · 1" ? "" : (trimmed.hasPrefix("new · ") ? String(trimmed.dropFirst("new · ".count)) : (trimmed == "·" ? "" : field.text))
            if !cleaned.isEmpty {
                Text(cleaned)
                    .font(Typography.font(.small, design: .monospaced))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .anatomyPart(part(field, node: node), text: field.text, font: .small)
            }
        } else if node.kind == .file && node.newFile && field.role == .addition && field.text.hasPrefix("new · ") {
            let suffix = String(field.text.dropFirst("new · ".count))
            Text(suffix)
                .font(Typography.font(.small, design: .monospaced))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .anatomyPart(part(field, node: node), text: field.text, font: .small)
        } else if node.kind == .emptyAction && isKey(field.role) {
            ReviewKeycapView(text: field.text, theme: theme)
                .anatomyPart("review.hintKey", text: field.text, font: .small)
        } else if node.kind == .emptyAction && (field.role == .action || field.role == .primaryAction) {
            Text(field.text.trimmingCharacters(in: .whitespaces))
                .font(Typography.font(.emphasis, weight: .medium))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
                .anatomyPart(part(field, node: node), text: field.text, font: .emphasis)
        } else {
            let step = fontStep(field, node: node)
            Text(attributed(field, bodyRow: bodyRow))
                .font(node.kind == .outcome && field.role == .done
                      ? (WordmarkFont.isAvailable ? .custom(WordmarkFont.postScriptName, fixedSize: step.rawValue) : Typography.font(step, design: .serif).italic())
                      : Typography.font(step, weight: weight(field, node: node), design: mono(field, node: node) ? .monospaced : .default))
                .foregroundStyle(ink(field))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(trailing(field, in: node) ? 1 : 0)
                .anatomyPart(part(field, node: node), text: field.text, font: step)
        }
    }

    @ViewBuilder
    private func settledFileMark(node: Wire.TaskReview.Node, field: Wire.TaskReview.Field) -> some View {
        let parentSection = document.nodes.values.first { $0.id == node.parentID }
        let sectionText = parentSection?.fields.first(where: { $0.role == .section })?.text ?? ""
        if sectionText.hasPrefix("Kept") {
            Image(systemName: "checkmark")
                .font(Typography.font(.small, weight: .semibold))
                .foregroundStyle(theme.roleColor(.done))
                .frame(width: Spacing.lg)
        } else if sectionText.hasPrefix("Rejected") {
            Image(systemName: "xmark")
                .font(Typography.font(.small, weight: .semibold))
                .foregroundStyle(theme.roleColor(.failure).opacity(0.8))
                .frame(width: Spacing.lg)
        } else {
            Image(systemName: "minus")
                .font(Typography.font(.small, weight: .semibold))
                .foregroundStyle(theme.roleColor(.textMuted))
                .frame(width: Spacing.lg)
        }
    }

    private func pressSectionToggle(_ node: Wire.TaskReview.Node) {
        if let actionIdx = node.fields.firstIndex(where: { $0.action != 0 }) {
            press(node, index: actionIdx)
        } else {
            let cmd = document.closedGroups.contains(node.line) ? "task_review_expand_all" : "task_review_collapse_settled"
            sendAction?(.executeCommand(name: cmd))
        }
    }

    private func actionKeys(_ node: Wire.TaskReview.Node) -> [Int] {
        node.fields.indices.filter { isKey(node.fields[$0].role) }
    }

    private func actionLabelIndex(_ node: Wire.TaskReview.Node, keyIndex: Int) -> Int? {
        node.fields.indices.suffix(from: keyIndex + 1)
            .prefix(while: { !isKey(node.fields[$0].role) })
            .first { node.fields[$0].role == .action || node.fields[$0].role == .primaryAction }
    }

    private func actionLabel(_ node: Wire.TaskReview.Node, keyIndex: Int) -> Wire.TaskReview.Field? {
        actionLabelIndex(node, keyIndex: keyIndex).map { node.fields[$0] }
    }

    private func available(_ field: Wire.TaskReview.Field, selectionVisible: Bool) -> Bool {
        if field.requiresReviewSelection { return document.offer != 0 && selectionVisible }
        if field.isReviewBulkDecision { return document.offer != 0 }
        return true
    }

    func press(_ node: Wire.TaskReview.Node, index: Int) {
        guard state.admitsPointer(document: document, field: node.fields[index]) else { return }
        sendAction?(.intent(windowID: pane.id, generation: document.generation, offer: document.offer,
                            intent: .field(line: node.line, index: UInt16(clamping: index))))
    }

    private func isKey(_ role: Wire.TaskReview.Role) -> Bool {
        [.key, .primaryKey, .keepKey, .rejectKey].contains(role)
    }

    private func ink(_ field: Wire.TaskReview.Field) -> Color {
        switch field.role {
        case .done, .added, .addition, .keepKey: return theme.roleColor(.done)
        case .removed, .removal, .rejectKey: return theme.roleColor(.failure)
        case .blocked: return theme.roleColor(.warning)
        case .key, .primaryKey, .primaryAction: return theme.roleColor(.minga)
        case .hunk: return theme.roleColor(.minga)
        case .meta, .section, .connector, .position, .action: return theme.roleColor(.textMuted)
        case .state:
            if let state = SpineState(wire: field.state) { return theme.stateColor(state) }
            return theme.roleColor(.textMuted)
        default: return theme.roleColor(.text)
        }
    }

    private func rowLeadingPadding(for kind: Wire.TaskReview.Kind) -> CGFloat {
        switch kind {
        case .change: TaskReviewMetrics.hunkLeading
        default: Spacing.xl
        }
    }

    private func fontStep(_ field: Wire.TaskReview.Field, node: Wire.TaskReview.Node) -> Typography.Step {
        if node.kind == .outcome && field.role == .done { return .completion }
        if (node.kind == .task || node.kind == .outcome) && field.role == .title { return .title }
        if node.kind == .section { return .small }
        if [.title, .file, .current, .primaryAction].contains(field.role)
            || (node.kind == .emptyAction && field.role == .action) {
            return .emphasis
        }
        return .body
    }

    private func weight(_ field: Wire.TaskReview.Field, node: Wire.TaskReview.Node) -> Font.Weight {
        field.role == .title || field.role == .section || isKey(field.role) ? .semibold : .regular
    }

    private func mono(_ field: Wire.TaskReview.Field, node: Wire.TaskReview.Node) -> Bool {
        [.file, .hunk, .position, .added, .removed, .diffCode, .connector].contains(field.role)
            || isKey(field.role) || node.kind == .header
    }

    private func part(_ field: Wire.TaskReview.Field, node: Wire.TaskReview.Node) -> String {
        switch field.role {
        case .file: "review.path"
        case .meta, .position: "review.metadata"
        case .section: "review.section"
        case .current: "review.change"
        case .diffCode, .added, .removed: "review.diff"
        case .title: node.kind == .task ? "review.taskTitle" : "review.title"
        default: "review.field"
        }
    }

    /// Highlight source ranges on the actual native field, including when its font is proportional.
    private func attributed(_ field: Wire.TaskReview.Field, bodyRow: TaskReviewBodyRow?) -> AttributedString {
        var result = AttributedString(field.text)
        guard let row = bodyRow else { return result }
        let range = Int(field.firstByte)..<Int(field.lastByte)
        func apply(_ columns: Range<Int>, color: Color) {
            let bytes = row.byteRange(columns: columns).clamped(to: range)
            guard !bytes.isEmpty else { return }
            let localStart = bytes.lowerBound - range.lowerBound
            let localEnd = bytes.upperBound - range.lowerBound
            let utf8 = field.text.utf8
            guard let first = utf8.index(utf8.startIndex, offsetBy: localStart, limitedBy: utf8.endIndex),
                  let last = utf8.index(utf8.startIndex, offsetBy: localEnd, limitedBy: utf8.endIndex),
                  let firstString = String.Index(first, within: field.text),
                  let lastString = String.Index(last, within: field.text),
                  let firstAttr = AttributedString.Index(firstString, within: result),
                  let lastAttr = AttributedString.Index(lastString, within: result) else { return }
            result[firstAttr..<lastAttr].backgroundColor = color
        }
        for match in pane.content.searchMatches where Int(match.row) == row.viewportRow {
            apply(Int(match.startCol)..<Int(match.endCol), color: theme.roleColor(.needsYou).opacity(match.isCurrent ? 0.5 : 0.25))
        }
        if let selection = pane.content.selection,
           (min(Int(selection.startRow), Int(selection.endRow))...max(Int(selection.startRow), Int(selection.endRow))).contains(row.viewportRow) {
            let allColumns = GUIDisplayColumnMap(row.logicalText).displayWidth
            let start: Int
            let end: Int
            switch selection.type {
            case .line:
                start = 0; end = allColumns
            case .block:
                start = Int(min(selection.startCol, selection.endCol))
                end = Int(max(selection.startCol, selection.endCol)) + 1
            case .char:
                start = row.viewportRow > Int(selection.startRow) ? 0 : Int(selection.startCol)
                end = row.viewportRow < Int(selection.endRow) ? allColumns : Int(selection.endCol) + 1
            }
            if end >= start { apply(start..<end, color: theme.selectionBg) }
        }
        if focused && pane.cursorViewportRow == row.viewportRow &&
            (document.selectedLine != row.node.line || pane.cursorColumn > 0) {
            let col = pane.cursorColumn
            apply(col..<(col + 1), color: theme.roleColor(.focus).opacity(0.5))
        }
        return result
    }
}

/// Recessed neutral monospaced shortcut keycap, decoupled from button label accent colors.
private struct ReviewKeycapView: View {
    let text: String
    let theme: ThemeColors

    var body: some View {
        Text(text)
            .font(Typography.font(.caption, weight: .semibold, design: .monospaced))
            .foregroundStyle(theme.roleColor(.textMuted))
            .padding(.horizontal, TaskReviewMetrics.keycapPaddingH)
            .frame(minWidth: TaskReviewMetrics.keycapMinWidth)
            .frame(height: TaskReviewMetrics.keycapHeight)
            .background(theme.roleColor(.surfaceBar), in: RoundedRectangle(cornerRadius: TaskReviewMetrics.keycapRadius))
            .overlay {
                RoundedRectangle(cornerRadius: TaskReviewMetrics.keycapRadius)
                    .strokeBorder(theme.roleColor(.border).opacity(0.45), lineWidth: Spacing.pixel)
            }
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// Progressively drops parent directory segments via `ViewThatFits` so the leaf filename stays clean.
private struct MiddleTruncatedPathView: View {
    let path: String
    let font: Font
    let dirColor: Color
    let leafColor: Color

    var body: some View {
        Group {
            if let slashIndex = path.lastIndex(of: "/") {
                let dir = String(path[..<slashIndex])
                let leaf = String(path[path.index(after: slashIndex)...])
                ViewThatFits(in: .horizontal) {
                    pathRow(prefix: dir.isEmpty ? "/" : "\(dir)/", leaf: leaf)
                        .fixedSize(horizontal: true, vertical: false)

                    if let parentSlash = dir.lastIndex(of: "/") {
                        let parentFolder = String(dir[dir.index(after: parentSlash)...])
                        pathRow(prefix: "…/\(parentFolder)/", leaf: leaf)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Text(leaf)
                        .font(font)
                        .foregroundStyle(leafColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else {
                Text(path)
                    .font(font)
                    .foregroundStyle(leafColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .accessibilityLabel(path)
    }

    private func pathRow(prefix: String, leaf: String) -> some View {
        HStack(spacing: 0) {
            Text(prefix)
                .font(font)
                .foregroundStyle(dirColor)
                .lineLimit(1)
            Text(leaf)
                .font(font)
                .foregroundStyle(leafColor)
                .lineLimit(1)
        }
    }
}

/// Structured values extracted from BEAM `:task` and `:summary` nodes without string guessing.
private struct ReviewSummaryData: Equatable {
    let state: SpineState?
    let title: String
    let celebrationWord: String?
    let metaSummary: String
    let addedText: String?
    let removedText: String?
    let kept: Int
    let rejected: Int
    let total: Int

    var decided: Int { kept + rejected }
    var pendingCount: Int { max(0, total - decided) }
    var allSettled: Bool { total > 0 && pendingCount == 0 }

    init?(taskNode: Wire.TaskReview.Node?, summaryNode: Wire.TaskReview.Node?) {
        guard taskNode != nil || summaryNode != nil else { return nil }

        self.state = taskNode?.fields.first(where: { $0.role == .state }).flatMap { SpineState(wire: $0.state) }
        self.title = taskNode?.fields.first(where: { $0.role == .title })?.text.trimmingCharacters(in: .whitespaces) ?? ""
        self.celebrationWord = taskNode?.fields.first(where: { $0.role == .done })?.text.trimmingCharacters(in: .whitespaces)

        let fields = summaryNode?.fields ?? []
        self.addedText = fields.first(where: { $0.role == .addition })?.text.trimmingCharacters(in: .whitespaces)
        self.removedText = fields.first(where: { $0.role == .removal })?.text.trimmingCharacters(in: .whitespaces)

        var metaHead = ""
        var keptCount = 0
        var totalCount = 0
        var rejectedCount = 0

        for field in fields where field.role == .meta {
            let text = field.text.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text == "·" { continue }
            if let match = Self.parseKeptProgress(text) {
                keptCount = match.kept
                totalCount = match.total
            } else if let rej = Self.parseRejectedCount(text) {
                rejectedCount = rej
            } else if metaHead.isEmpty {
                metaHead = text
            }
        }

        // Strip trailing "· " separator or leading state word prefix using SpineState tokens.
        var cleanMeta = metaHead
        for stateCase in SpineState.allCases {
            let prefix = stateCase.word + " "
            if cleanMeta.localizedLowercase.hasPrefix(prefix.localizedLowercase) {
                cleanMeta = String(cleanMeta.dropFirst(prefix.count))
                break
            }
        }
        self.metaSummary = cleanMeta
        self.kept = keptCount
        self.rejected = rejectedCount
        self.total = totalCount
    }

    private static func parseKeptProgress(_ text: String) -> (kept: Int, total: Int)? {
        let stripped = text.trimmingCharacters(in: CharacterSet(charactersIn: "· "))
        let parts = stripped.split(separator: " ")
        guard parts.count >= 5,
              parts[1] == "of",
              parts[3].hasPrefix("change"),
              parts[4] == "kept",
              let kept = Int(parts[0]),
              let total = Int(parts[2]) else { return nil }
        return (kept, total)
    }

    private static func parseRejectedCount(_ text: String) -> Int? {
        let stripped = text.trimmingCharacters(in: CharacterSet(charactersIn: "· "))
        let parts = stripped.split(separator: " ")
        guard parts.count == 2, parts[1] == "rejected", let count = Int(parts[0]) else { return nil }
        return count
    }
}

/// Forward native wheel input as a viewport intent. Only a fractional gesture remainder
/// is local; the next committed anchor, not an independent SwiftUI offset, moves the rows.
private struct ReviewWheelCapture: NSViewRepresentable {
    let scroll: (Int16) -> Void
    func makeNSView(context: Context) -> Capture { Capture() }
    func updateNSView(_ view: Capture, context: Context) { view.scroll = scroll }

    final class Capture: NSView {
        var scroll: ((Int16) -> Void)?
        var remainder: CGFloat = 0

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.window === window, event.type == .scrollWheel else { return nil }
            return super.hitTest(point)
        }

        override func scrollWheel(with event: NSEvent) {
            if event.phase == .began { remainder = 0 }
            let delta = event.hasPreciseScrollingDeltas ? -event.scrollingDeltaY / TaskReviewFit.rowPitch : -event.scrollingDeltaY
            remainder += delta
            let rows = Int16(clamping: Int(remainder.rounded(.towardZero)))
            if rows != 0 {
                remainder -= CGFloat(rows)
                scroll?(rows)
            }
            if event.phase == .ended || event.phase == .cancelled { remainder = 0 }
        }
    }
}
