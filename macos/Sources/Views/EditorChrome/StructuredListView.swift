import AppKit
import MingaProtocol
import SwiftUI

/// Native drawer view rendering any committed `Wire.StructuredList` purely from semantic fields, controls, and flags.
public struct StructuredListView: View {
    public enum Action: Equatable, Sendable {
        case trigger(surface: Wire.StructuredListSurface, offer: UInt64, actionID: String, rowID: UInt64)
        case triggerPayload(
            surface: Wire.StructuredListSurface, offer: UInt64, actionID: String,
            rowID: UInt64, auxID: UInt64, payload: String
        )
    }

    private let state: StructuredListState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme
    @GestureState private var resizeTranslation: CGFloat = 0

    public init(state: StructuredListState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
        self.state = state
        self.sendAction = sendAction
        self.availableHeight = availableHeight
    }

    public var body: some View {
        let list = state.list
        let isInstallLog = list.surface == .installOutput && list.flags.contains(.contiguousIDs)
        let allowsHits = !list.flags.contains(.requiresFocusForHitTesting) || list.focused
        let isResizable = list.flags.contains(.resizable) && (10...60).contains(list.heightPercent)
        let targetHeight = isResizable
            ? Self.height(percent: list.heightPercent, available: availableHeight)
            : max(availableHeight * ListDrawerMetrics.defaultShare, ListDrawerMetrics.minimumHeight)
        let displayedHeight = isResizable
            ? Self.clamp(targetHeight - resizeTranslation, available: availableHeight)
            : targetHeight

        VStack(spacing: 0) {
            if isResizable {
                resizeHandle(list, height: targetHeight)
            } else {
                Rectangle()
                    .fill(list.focused ? theme.roleColor(.focus) : theme.roleColor(.border).opacity(0.55))
                    .frame(height: Spacing.pixel)
            }

            if !list.controls.filter({ $0.kind == .filter || $0.kind == .toolbar }).isEmpty {
                ViewThatFits(in: .horizontal) {
                    controlHeader(list, compact: false)
                    controlHeader(list, compact: true)
                }
                .padding(.horizontal, ListDrawerMetrics.sideInset)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .background(theme.roleColor(.surfaceBar))
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(theme.roleColor(.border).opacity(0.28))
                        .frame(height: Spacing.pixel)
                }
            } else {
                header(list)
            }

            if isInstallLog {
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(0.28))
                    .frame(height: Spacing.pixel)
            }

            bodyContent(list)

            if !list.footerCaption.isEmpty || list.controls.contains(where: { $0.kind == .footer }) {
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(0.28))
                    .frame(height: Spacing.pixel)
                footer(list)
            }
        }
        .frame(height: displayedHeight)
        .background(theme.roleColor(.surface))
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .allowsHitTesting(allowsHits)
        .modifier(OptionalTextSelectionDisabled(disabled: isInstallLog))
        .accessibilityLabel(isInstallLog ? "\(list.title) install output" : list.title)
        .modifier(OptionalAccessibilityIdentifier(id: list.surface == .output ? "output-drawer" : nil))
    }

    public static func height(percent: UInt8, available: CGFloat) -> CGFloat {
        clamp(available * CGFloat(percent) / 100, available: available)
    }

    private static func clamp(_ height: CGFloat, available: CGFloat) -> CGFloat {
        min(max(height, 100), max(available * 0.6, 100))
    }

    private func resizeHandle(_ list: Wire.StructuredList, height: CGFloat) -> some View {
        Rectangle()
            .fill(list.focused ? theme.accent : theme.treeSeparatorFg)
            .frame(height: Spacing.pixel)
            .padding(.vertical, Spacing.hairline)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: Spacing.pixel)
                    .updating($resizeTranslation) { value, translation, _ in
                        translation = value.translation.height
                    }
                    .onEnded { value in
                        guard availableHeight > 0 else { return }
                        let percent = (height - value.translation.height) / availableHeight * 100
                        resize(to: Int(percent.rounded()), list: list)
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("\(list.title) drawer height")
            .accessibilityValue("\(list.heightPercent) percent")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(to: Int(list.heightPercent) + 5, list: list)
                case .decrement: resize(to: Int(list.heightPercent) - 5, list: list)
                @unknown default: break
                }
            }
    }

    private func resize(to percent: Int, list: Wire.StructuredList) {
        let clamped = UInt64(min(max(percent, 10), 60))
        emit(actionID: "resize", rowID: clamped, from: list)
    }

    private func controlHeader(_ list: Wire.StructuredList, compact: Bool) -> some View {
        let filters = list.controls.filter { $0.kind == .filter }
        let toolbar = list.controls.filter { $0.kind == .toolbar }
        return HStack(spacing: ListDrawerMetrics.headerGap) {
            Text(list.title)
                .font(Typography.font(.body, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(theme.roleColor(.text))
                .accessibilityAddTraits(.isHeader)
                .anatomyPart("drawer.title", text: list.title, font: .body)
                .fixedSize()
            if !list.subtitle.isEmpty {
                let parts = list.subtitle.components(separatedBy: " · ")
                HStack(spacing: Spacing.lg) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        Text(part)
                            .font(Typography.font(.body))
                            .foregroundStyle(part.localizedCaseInsensitiveContains(SpineState.failed.word) ? theme.roleColor(.failure) : theme.roleColor(.textMuted))
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            }
            ForEach(Array(filters.enumerated()), id: \.offset) { _, control in
                controlPill(control, list: list, compact: compact)
            }
            Spacer(minLength: 0)
            ForEach(Array(toolbar.enumerated()), id: \.offset) { _, control in
                if !control.key.isEmpty && (controlSymbol(control) == nil || (list.surface == .installOutput && !list.flags.contains(.resizable))) {
                    toolbarHintControl(control, list: list, compact: compact)
                } else {
                    controlPill(control, list: list, compact: compact)
                }
            }
        }
    }

    private func toolbarHintControl(_ control: Wire.StructuredListControl, list: Wire.StructuredList, compact: Bool) -> some View {
        let a11yLabel = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
        return Button {
            emit(actionID: control.actionID, rowID: 0, from: list)
        } label: {
            HStack(spacing: Spacing.xs) {
                Text(control.key)
                    .font(Typography.font(.small, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.roleColor(.focus))
                if !compact {
                    Text(control.label)
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(control.flags.contains(.disabled))
        .fixedSize()
        .accessibilityLabel(a11yLabel)
        .help("\(a11yLabel) (\(control.key))")
    }

    private func controlPill(_ control: Wire.StructuredListControl, list: Wire.StructuredList, compact: Bool) -> some View {
        let displayLabel: String = {
            if !control.value.isEmpty {
                return control.actionID == "open_query" ? "\u{201C}\(control.value)\u{201D}" : control.value
            }
            return control.label
        }()
        let symbol = controlSymbol(control)
        let hasCompactIdentifier = symbol != nil || !control.key.isEmpty
        let showLabel = !compact || !hasCompactIdentifier
        let labelText: String = {
            guard compact, !hasCompactIdentifier, let paren = displayLabel.range(of: " (") else {
                return displayLabel
            }
            let prefix = displayLabel[..<paren.lowerBound]
            return prefix.isEmpty ? displayLabel : String(prefix)
        }()
        let isActive = control.flags.contains(.active)
        let isFilter = control.kind == .filter
        let a11yLabel = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
        let helpText = control.key.isEmpty ? a11yLabel : "\(a11yLabel) (\(control.key))"
        return Button {
            emit(actionID: control.actionID, rowID: 0, from: list)
        } label: {
            HStack(spacing: Spacing.md) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(Typography.font(.body))
                        .foregroundStyle(isActive ? theme.roleColor(.focus) : theme.roleColor(.textMuted))
                        .accessibilityHidden(true)
                }
                if showLabel {
                    Text(labelText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(isFilter ? (isActive ? theme.roleColor(.focus) : theme.roleColor(.textMuted)) : theme.roleColor(.text))
                }
                if !control.key.isEmpty {
                    Text(control.key)
                        .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.focus))
                        .accessibilityHidden(true)
                }
            }
            .font(Typography.font(.body))
            .padding(.horizontal, isFilter ? Spacing.md : ListDrawerMetrics.pillSide)
            .frame(height: ListDrawerMetrics.pillHeight)
            .background {
                if isFilter {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .fill(isActive ? theme.roleColor(.focus).opacity(0.12) : Color.clear)
                } else {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .fill(theme.roleColor(.text).opacity(ListDrawerFill.chip))
                }
            }
            .overlay {
                if isFilter && isActive {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .strokeBorder(theme.roleColor(.focus).opacity(0.40), lineWidth: Spacing.pixel)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .disabled(control.flags.contains(.disabled))
        .fixedSize()
        .accessibilityLabel(a11yLabel)
        .accessibilityValue(control.value)
        .help(helpText)
    }

    private func controlSymbol(_ control: Wire.StructuredListControl) -> String? {
        switch control.actionID {
        case "open_levels": "line.3.horizontal.decrease.circle"
        case "open_subsystems": "square.stack"
        case "open_query": "magnifyingglass"
        case "reset_filters": "arrow.counterclockwise"
        case "follow_latest": control.flags.contains(.active) ? "pin" : "arrow.down.to.line"
        case "close": "xmark"
        default: nil
        }
    }

    private func header(_ list: Wire.StructuredList) -> some View {
        let hasTruncatingTitle = list.flags.contains(.showCurrentArrow) || !list.statusLabel.isEmpty
        return HStack(spacing: ListDrawerMetrics.headerGap) {
            if hasTruncatingTitle {
                Text(list.title)
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.editorFg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .anatomyPart("drawer.title", text: list.title, font: .emphasis)
            } else {
                Text(list.title)
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.editorFg)
                    .anatomyPart("drawer.title", text: list.title, font: .emphasis)
                    .fixedSize()
            }
            if !list.statusLabel.isEmpty {
                let mark = statusMark(list.status)
                HStack(spacing: Spacing.sm) {
                    StateMark(state: mark.spine, color: mark.running ? theme.stateColor(.waiting) : nil)
                        .frame(width: Spacing.md, height: Spacing.md)
                    Text(list.statusLabel)
                        .font(Typography.font(.body))
                        .foregroundStyle(mark.spine == .failed ? theme.stateColor(.failed) : theme.chromeSecondaryFg)
                        .lineLimit(1)
                }
                .anatomyPart("drawer.state", text: list.statusLabel)
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: Spacing.md)
            ForEach(list.hints, id: \.key) { hint in
                if !hint.actionID.isEmpty {
                    let label = hint.accessibilityLabel.isEmpty ? hint.label : hint.accessibilityLabel
                    Button {
                        emit(actionID: hint.actionID, rowID: 0, from: list)
                    } label: {
                        ListDrawerHintPill(key: hint.key, label: hint.label)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(label)
                    .help("\(label) (\(hint.key))")
                } else {
                    ListDrawerHintPill(key: hint.key, label: hint.label)
                }
            }
            .layoutPriority(1)
        }
        .listDrawerHeader(surfaceFg: theme.editorFg)
    }

    private func footer(_ list: Wire.StructuredList) -> some View {
        let footerControls = list.controls.filter { $0.kind == .footer }
        return HStack(spacing: ListDrawerMetrics.headerGap) {
            Text(list.footerCaption)
                .font(Typography.font(.body))
                .foregroundStyle(theme.chromeSecondaryFg)
                .lineLimit(1)
                .anatomyPart("drawer.footer", text: list.footerCaption, font: .body)
            Spacer(minLength: Spacing.md)
            ForEach(Array(footerControls.enumerated()), id: \.offset) { _, control in
                let a11y = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                Button {
                    emit(actionID: control.actionID, rowID: 0, from: list)
                } label: {
                    HStack(spacing: Spacing.md) {
                        Text(control.label)
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.chromeSecondaryFg)
                        if !control.key.isEmpty {
                            Text(control.key)
                                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.accent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(a11y)
                .help(control.key.isEmpty ? a11y : "\(a11y) (\(control.key))")
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, ListDrawerMetrics.sideInset)
        .frame(maxWidth: .infinity, minHeight: ListDrawerMetrics.rowHeight, alignment: .leading)
        .anatomyPart("drawer.hints")
    }

    @ViewBuilder
    private func bodyContent(_ list: Wire.StructuredList) -> some View {
        if list.surface == .output {
            OutputStructuredRows(state: state, list: list) { actionID, rowID, auxID, payload in
                if let auxID {
                    emitPayload(actionID: actionID, rowID: rowID, auxID: auxID, payload: payload ?? "", from: list)
                } else {
                    emit(actionID: actionID, rowID: rowID, from: list)
                }
            }
            .id(list.offer)
        } else if list.surface == .installOutput && list.flags.contains(.contiguousIDs) {
            installOutputBody(list)
        } else {
            standardListBody(list)
        }
    }

    private func installOutputBody(_ list: Wire.StructuredList) -> some View {
        let rows = state.rows
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: ListDrawerMetrics.monoRowSpacing) {
                    ForEach(rows.refs) { ref in
                        installOutputRow(rows[ref.index], list: list).id(ref.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Spacing.sm)
                .modernOverlayScrollbars()
            }
            .onAppear {
                revealInstallLine(list: list, newest: rows.lastID, proxy: proxy)
            }
            .onChange(of: InstallRevealKey(offer: list.offer, follow: list.flags.contains(.follow), selected: list.selectedID, newest: rows.lastID)) { _, _ in
                revealInstallLine(list: list, newest: rows.lastID, proxy: proxy)
            }
        }
    }

    private struct InstallRevealKey: Equatable {
        let offer: UInt64
        let follow: Bool
        let selected: UInt64
        let newest: UInt64?
    }

    private func revealInstallLine(list: Wire.StructuredList, newest: UInt64?, proxy: ScrollViewProxy) {
        let follow = list.flags.contains(.follow)
        let target = follow ? (newest ?? 0) : list.selectedID
        guard target != 0 else { return }
        proxy.scrollTo(target, anchor: follow ? .bottom : .center)
    }

    private func installOutputRow(_ row: Wire.StructuredListRow, list: Wire.StructuredList) -> some View {
        let failing = row.id == list.markedID && list.markedID != 0
        let cursor = list.focused && row.id == list.selectedID && !failing
        let failed = theme.stateColor(.failed)
        return Button {
            emit(actionID: "select", rowID: row.id, from: list)
        } label: {
            Text(row.title.isEmpty ? " " : row.title)
                .font(Typography.font(.body, design: .monospaced))
                .foregroundStyle(theme.popupFg)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, minHeight: ListDrawerMetrics.monoLineHeight, alignment: .leading)
                .padding(.horizontal, ListDrawerMetrics.sideInset)
                .background {
                    if failing {
                        Rectangle().fill(failed.opacity(ListDrawerFill.tint))
                    } else if cursor {
                        Rectangle().fill(theme.treeSelectionBg.opacity(ListDrawerFill.selected))
                    }
                }
                .overlay(alignment: .leading) {
                    if failing {
                        Rectangle().fill(failed).frame(width: ListDrawerMetrics.selectionEdgeWidth)
                            .anatomyPart("output.failing", text: row.title)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .anatomyPart("output.body", text: row.title, font: .body)
        .accessibilityLabel(row.title)
        .accessibilityValue(failing ? "failing line" : "")
        .accessibilityAddTraits(list.selectedID == row.id ? .isSelected : [])
    }

    private func standardListBody(_ list: Wire.StructuredList) -> some View {
        let rows = state.rows
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: ListDrawerMetrics.rowGap) {
                    if let empty = list.empty {
                        emptyBody(empty, list: list)
                            .padding(.horizontal, Spacing.lg)
                    } else {
                        let metaWidth = metaColumnWidth(for: rows)
                        ForEach(rows.refs) { ref in
                            listRow(rows[ref.index], list: list, metaWidth: metaWidth)
                                .id(ref.id)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Spacing.sm)
                .modernOverlayScrollbars()
            }
            .modifier(RetainListDrawerViewport(
                viewport: state.viewport,
                key: list.offer != 0 ? .structuredList(
                    surface: list.surface, offer: list.offer, selected: list.selectedID,
                    emptySelection: list.empty?.selected
                ) : nil
            ) {
                if list.selectedID != 0 { proxy.scrollTo(list.selectedID) }
                if let selected = list.empty?.selected { proxy.scrollTo(Int(selected)) }
            })
        }
    }

    private func listRow(_ row: Wire.StructuredListRow, list: Wire.StructuredList, metaWidth: CGFloat) -> some View {
        let isExtensions = list.surface == .installOutput && !list.flags.contains(.contiguousIDs)
        let showCurrentArrow = list.flags.contains(.showCurrentArrow)
        let isCurrent = showCurrentArrow && row.id == list.currentID
        let isSelected = (!list.flags.contains(.selectionOnlyWhenFocused) || list.focused) && row.id == list.selectedID
        let color = toneColor(row.tone)
        let marksEdge = row.flags.contains(.edgeMark) || isSelected
        let edgeColor = isSelected ? theme.roleColor(.focus) : (row.tone == .none ? theme.roleColor(.focus) : color)
        let useRowA11y = !row.subtitle.isEmpty || showCurrentArrow
        let accessibilityLbl = row.subtitle.isEmpty ? row.title : "\(row.title), \(row.subtitle)"
        let accessibilityVal = isCurrent ? "current" : ""

        return HStack(spacing: Spacing.sm) {
            Button {
                emit(actionID: "visit", rowID: row.id, from: list)
            } label: {
                HStack(alignment: .center, spacing: Spacing.lg) {
                    leadingMark(row: row, showCurrentArrow: showCurrentArrow, isCurrent: isCurrent, color: color)
                    Text(row.title)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(row.flags.contains(.titleAccent) ? theme.roleColor(.focus) : theme.roleColor(.text))
                        .lineLimit(1)
                        .truncationMode(row.flags.contains(.titleTruncateHead) ? .head : .tail)
                        .anatomyPart("listRow.title", text: row.title, font: .body)
                    if !row.subtitle.isEmpty {
                        Text(row.subtitle)
                            .font(Typography.font(.body))
                            .foregroundStyle(row.tone == .error ? theme.roleColor(.failure) : theme.roleColor(.textMuted))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: Spacing.xl)
                    if !row.badge.isEmpty || !row.meta.isEmpty {
                        HStack(alignment: .center, spacing: Spacing.lg) {
                            if !row.badge.isEmpty {
                                Text(row.badge)
                                    .font(Typography.font(.small))
                                    .padding(.horizontal, ListDrawerMetrics.chipSide)
                                    .padding(.vertical, Spacing.hairline)
                                    .background(theme.roleColor(.text).opacity(ListDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.sm))
                            }
                            if !row.meta.isEmpty {
                                Text(row.meta)
                                    .font(Typography.font(.body, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(row.tone == .none ? theme.roleColor(.textMuted) : color)
                                    .frame(width: metaWidth, alignment: .trailing)
                            }
                        }
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                        .layoutPriority(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(OptionalRowAccessibility(enabled: useRowA11y, label: accessibilityLbl, value: accessibilityVal))
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if !row.actions.isEmpty {
                HStack(spacing: Spacing.sm) {
                    ForEach(Array(row.actions.enumerated()), id: \.offset) { _, action in
                        let a11y = action.accessibilityLabel.isEmpty ? action.label : action.accessibilityLabel
                        Button {
                            emit(actionID: action.actionID, rowID: row.id, from: list)
                        } label: {
                            Text(action.label)
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.roleColor(.text))
                                .padding(.horizontal, Spacing.md)
                                .frame(height: 20)
                                .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: Radius.sm))
                                .overlay(
                                    RoundedRectangle(cornerRadius: Radius.sm)
                                        .strokeBorder(theme.roleColor(.border).opacity(0.28), lineWidth: Spacing.pixel)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(a11y)
                    }
                }
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, ListDrawerMetrics.sideInset)
        .padding(.vertical, isExtensions ? 0 : Spacing.sm)
        .frame(minHeight: isExtensions ? 28 : ListDrawerMetrics.rowHeight)
        .background {
            ZStack {
                Rectangle().fill(row.flags.contains(.tinted) ? color.opacity(ListDrawerFill.tint) : Color.clear)
                if isSelected {
                    Rectangle().fill(theme.roleColor(.focus).opacity(0.12))
                }
            }
        }
        .overlay(alignment: .leading) {
            if marksEdge {
                Rectangle().fill(edgeColor).frame(width: ListDrawerMetrics.selectionEdgeWidth)
                    .modifier(OptionalAnatomyPart(active: isSelected, name: "listRow.selection", text: row.title))
                    .allowsHitTesting(false)
            }
        }
        .anatomyPart("listRow")
    }

    @ViewBuilder
    private func leadingMark(row: Wire.StructuredListRow, showCurrentArrow: Bool, isCurrent: Bool, color: Color) -> some View {
        if showCurrentArrow {
            Text(isCurrent ? "→" : "")
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.accent)
                .frame(width: ListDrawerMetrics.iconWidth)
                .accessibilityHidden(true)
        } else if let symbol = glyphSymbol(row.glyph) {
            Image(systemName: symbol)
                .font(Typography.font(.title, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: ListDrawerMetrics.iconWidth)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func emptyBody(_ empty: Wire.EmptyList, list: Wire.StructuredList) -> some View {
        EmptyListHeader(empty: empty, textColor: theme.editorFg, mutedColor: theme.editorFg)
            .padding(.leading, EmptyStateMetrics.inset)
            .padding(.top, EmptyStateMetrics.inset)
            .padding(.bottom, EmptyStateMetrics.whyToActions)
        EmptyListActions(
            empty: empty, textColor: theme.editorFg, accentColor: theme.editorFg,
            selectionColor: theme.treeSelectionBg.opacity(0.4), selectedTextColor: theme.editorFg,
            showsSelectionEdge: true
        ) { action in
            emit(actionID: action.id, rowID: 0, from: list)
        }
    }

    private func metaColumnWidth(for rows: StructuredListState.Rows) -> CGFloat {
        let font = NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        return rows.reduce(0) { widest, row in
            guard !row.meta.isEmpty else { return widest }
            return max(widest, ceil((row.meta as NSString).size(withAttributes: [.font: font]).width))
        }
    }

    private func statusMark(_ status: Wire.StructuredListStatus) -> (spine: SpineState, running: Bool) {
        switch status {
        case .waiting: (.waiting, false)
        case .working, .loading: (.working, true)
        case .ready, .empty: (.done, false)
        case .error: (.failed, false)
        }
    }

    private func toneColor(_ tone: Wire.StructuredListTone) -> Color {
        switch tone {
        case .error: theme.roleColor(.failure)
        case .warning: theme.roleColor(.warning)
        case .accent: theme.roleColor(.focus)
        case .success: theme.roleColor(.done)
        case .none, .info, .hint, .muted: theme.roleColor(.textMuted)
        }
    }

    private func glyphSymbol(_ glyph: Wire.StructuredListGlyph) -> String? {
        switch glyph {
        case .none, .currentArrow: nil
        case .error, .failed: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle"
        case .hint: "circle"
        case .debug: "ant"
        case .waiting: "clock"
        case .working: "arrow.triangle.2.circlepath"
        case .done: "checkmark.circle.fill"
        default: nil
        }
    }

    private func emit(actionID: String, rowID: UInt64, from presented: Wire.StructuredList) {
        let current = state.list
        let staleOK = presented.surface == .installOutput && actionID == "close"
        guard staleOK || current.offer == presented.offer else { return }
        if presented.surface == .output, actionID == "visit" {
            guard state.row(id: rowID)?.flags.contains(.actionable) == true else { return }
        }
        sendAction?(.trigger(surface: presented.surface, offer: presented.offer, actionID: actionID, rowID: rowID))
    }

    private func emitPayload(actionID: String, rowID: UInt64, auxID: UInt64, payload: String, from presented: Wire.StructuredList) {
        guard state.list.offer == presented.offer else { return }
        sendAction?(.triggerPayload(
            surface: presented.surface, offer: presented.offer, actionID: actionID,
            rowID: rowID, auxID: auxID, payload: payload
        ))
    }
}

/// The viewport may get ahead of its committed hold. Only a new offer or a committed resume can replace a valid local reading position.
struct OutputDrawerScroll {
    enum Destination: Equatable {
        case top(UInt64)
        case bottom(UInt64)
    }

    private(set) var readingAnchor: UInt64?
    private var scrollSequence: UInt32 = 0
    private var appliedResume: UInt32?
    private var reportedAnchor: UInt64?
    private var reportedResume: UInt32 = 0

    mutating func hold(at id: UInt64) -> UInt32? {
        guard readingAnchor != id else { return nil }
        readingAnchor = id
        scrollSequence = scrollSequence == UInt32.max ? 1 : scrollSequence + 1
        return scrollSequence
    }

    mutating func observe(at id: UInt64, list: Wire.StructuredList) -> Bool {
        if !list.flags.contains(.follow) { readingAnchor = id }
        guard reportedAnchor != id || reportedResume != list.resumeGeneration else { return false }
        reportedAnchor = id
        reportedResume = list.resumeGeneration
        return true
    }

    mutating func update(
        state: StructuredListState, previous: Wire.StructuredList?,
        newestChanged: Bool, firstVisible: UInt64?, selectionVisible: Bool, isUserScrolling: Bool
    ) -> Destination? {
        let next = state.list
        guard next.offer != 0 else { return nil }
        if appliedResume == nil {
            scrollSequence = next.scrollSequence
            appliedResume = next.resumeGeneration
        }
        let following = next.flags.contains(.follow)
        if previous == nil {
            readingAnchor = following || next.anchorID == 0 ? nil : state.clampedAnchor(next.anchorID)
            if let readingAnchor { return .top(readingAnchor) }
            return state.rows.lastID.map { .bottom($0) }
        }

        let settled = next.scrollSequence == scrollSequence
        if following, settled, next.resumeGeneration != appliedResume {
            appliedResume = next.resumeGeneration
            readingAnchor = nil
            return state.rows.lastID.map { .bottom($0) }
        }

        if let previous, !following, settled, next.resumeGeneration == previous.resumeGeneration,
           next.selectedID != previous.selectedID,
           state.contains(id: previous.selectedID), state.contains(id: next.selectedID),
           !selectionVisible {
            readingAnchor = next.selectedID
            return .top(next.selectedID)
        }

        if let readingAnchor {
            let clamped = state.clampedAnchor(readingAnchor)
            self.readingAnchor = clamped
            return clamped == readingAnchor ? nil : clamped.map(Destination.top)
        }
        if !following {
            readingAnchor = firstVisible ?? (next.anchorID == 0 ? nil : state.clampedAnchor(next.anchorID))
            return nil
        }
        if newestChanged, !isUserScrolling {
            return state.rows.lastID.map { .bottom($0) }
        }
        return nil
    }
}

private struct OutputStructuredRows: View {
    let state: StructuredListState
    let list: Wire.StructuredList
    let send: (String, UInt64, UInt64?, String?) -> Void

    @Environment(\.themeColors) private var theme
    @State private var position = ScrollPosition(idType: UInt64.self)
    @State private var atBottom = true
    @State private var phase = ScrollPhase.idle
    @State private var visibleIDs: [UInt64] = []
    @State private var scroll = OutputDrawerScroll()

    private struct Target: Equatable {
        let list: Wire.StructuredList
        let first: UInt64?
        let newest: UInt64?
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
            let rows = state.rows
            let target = Target(list: list, first: rows.firstID, newest: rows.lastID)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: ListDrawerMetrics.rowGap) {
                    ForEach(rows.refs) { ref in
                        outputRowView(rows[ref.index])
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical, Spacing.xs)
                .modernOverlayScrollbars()
            }
            .scrollPosition($position, anchor: .top)
            .onChange(of: target, initial: true, applyScrollTarget)
            .onScrollTargetVisibilityChange(idType: UInt64.self, threshold: 0.01) { ids in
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
        let following = list.flags.contains(.follow)
        guard !following || !atBottom,
              let id = visibleIDs.min() ?? position.viewID(type: UInt64.self),
              state.contains(id: id), let sequence = scroll.hold(at: id) else { return }
        send("scroll_away", id, UInt64(sequence), "")
    }

    private func reportObservedViewport() {
        guard !isUserScrolling, let id = visibleIDs.min(),
              state.contains(id: id), scroll.observe(at: id, list: list) else { return }
        send("observe_viewport", id, UInt64(list.resumeGeneration), "")
    }

    private func applyScrollTarget(_ old: Target, _ new: Target) {
        switch scroll.update(
            state: state, previous: old == new ? nil : old.list,
            newestChanged: old.newest != new.newest, firstVisible: visibleIDs.min(),
            selectionVisible: visibleIDs.contains(new.list.selectedID), isUserScrolling: isUserScrolling
        ) {
        case .top(let id): position.scrollTo(id: id, anchor: .top)
        case .bottom(let id):
            position.scrollTo(id: id, anchor: .bottom)
            if old != new, old.newest == new.newest, atBottom { reportObservedViewport() }
        case nil: reportObservedViewport()
        }
    }

    private func outputRowView(_ row: Wire.StructuredListRow) -> some View {
        let selected = row.id == list.selectedID
        let edge = row.flags.contains(.edgeMark) || selected
        let color = outputToneColor(row.tone)
        let a11yParts = [glyphWord(row.glyph), row.title, row.badge, row.meta].compactMap { $0 }.filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: Spacing.lg) {
                Button {
                    send("select", row.id, nil, nil)
                } label: {
                    HStack(alignment: .center, spacing: Spacing.lg) {
                        severityMark(row.glyph, color: color)
                        Text(row.title)
                            .font(Typography.font(.emphasis))
                            .foregroundStyle(theme.editorFg)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .anatomyPart("listRow.title", text: row.title, font: .emphasis)
                        HStack(alignment: .center, spacing: Spacing.lg) {
                            if !row.badge.isEmpty {
                                Text(row.badge)
                                    .font(Typography.font(.small))
                                    .padding(.horizontal, ListDrawerMetrics.chipSide)
                                    .padding(.vertical, Spacing.hairline)
                                    .background(theme.editorFg.opacity(ListDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.sm))
                            }
                            if !row.meta.isEmpty {
                                Text(row.meta)
                                    .font(Typography.font(.body))
                                    .monospacedDigit()
                            }
                        }
                        .foregroundStyle(theme.chromeSecondaryFg)
                        .lineLimit(1)
                        .fixedSize()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(a11yParts.joined(separator: ", "))
                .accessibilityAddTraits(selected ? .isSelected : [])
                if row.flags.contains(.actionable) {
                    Button {
                        send("visit", row.id, nil, nil)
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
            .padding(.horizontal, ListDrawerMetrics.sideInset)
            .padding(.vertical, Spacing.sm)
            .frame(minHeight: ListDrawerMetrics.rowHeight)
            if !row.subtitle.isEmpty {
                Button {
                    send("select", row.id, nil, nil)
                } label: {
                    Text(row.subtitle)
                        .font(Typography.font(.body, design: .monospaced))
                        .lineSpacing(ListDrawerMetrics.monoLineSpacing)
                        .foregroundStyle(theme.editorFg.opacity(ListDrawerFill.traceText))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Spacing.lg)
                        .padding(.vertical, Spacing.md)
                        .background(theme.editorBg.opacity(ListDrawerFill.traceBlock), in: RoundedRectangle(cornerRadius: Radius.md))
                        .accessibilityLabel("Stack trace")
                        .accessibilityValue(row.subtitle)
                }
                .buttonStyle(.plain)
                .padding(.leading, ListDrawerMetrics.sideInset + ListDrawerMetrics.iconWidth + Spacing.lg)
                .padding(.trailing, ListDrawerMetrics.sideInset)
                .padding(.bottom, Spacing.md + Spacing.hairline)
            }
        }
        .background {
            ZStack {
                Rectangle().fill(row.flags.contains(.tinted) ? color.opacity(ListDrawerFill.tint) : theme.editorFg.opacity(ListDrawerFill.row))
                if selected {
                    Rectangle().fill(theme.treeSelectionBg.opacity(ListDrawerFill.selected))
                }
            }
        }
        .overlay(alignment: .leading) {
            if edge {
                Rectangle()
                    .fill(color)
                    .frame(width: ListDrawerMetrics.selectionEdgeWidth)
                    .allowsHitTesting(false)
            }
        }
        .anatomyPart("listRow")
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("output-drawer-row-\(row.id)")
    }

    private func severityMark(_ glyph: Wire.StructuredListGlyph, color: Color) -> some View {
        Group {
            if glyph == .error {
                FailureMark(color: color)
                    .frame(width: Typography.Step.title.rawValue, height: Typography.Step.title.rawValue)
            } else {
                let symbol: String = switch glyph {
                case .debug: "ant"
                case .info: "info.circle"
                case .warning: "exclamationmark.triangle.fill"
                default: "circle"
                }
                Image(systemName: symbol)
                    .font(Typography.font(.title, weight: .semibold))
                    .foregroundStyle(color)
            }
        }
        .frame(width: ListDrawerMetrics.iconWidth)
        .accessibilityHidden(true)
    }

    private func outputToneColor(_ tone: Wire.StructuredListTone) -> Color {
        switch tone {
        case .warning: theme.gutterWarningFg
        case .error: theme.gutterErrorFg
        default: theme.chromeSecondaryFg
        }
    }

    private func glyphWord(_ glyph: Wire.StructuredListGlyph) -> String? {
        switch glyph {
        case .debug: "Debug"
        case .info: "Info"
        case .warning: "Warning"
        case .error: "Error"
        default: nil
        }
    }
}

private struct OptionalRowAccessibility: ViewModifier {
    let enabled: Bool
    let label: String
    let value: String

    func body(content: Content) -> some View {
        if enabled {
            content
                .accessibilityLabel(label)
                .accessibilityValue(value)
        } else {
            content
        }
    }
}

private struct OptionalTextSelectionDisabled: ViewModifier {
    let disabled: Bool

    func body(content: Content) -> some View {
        if disabled {
            content.textSelection(.disabled)
        } else {
            content
        }
    }
}

private struct OptionalAccessibilityIdentifier: ViewModifier {
    let id: String?

    func body(content: Content) -> some View {
        if let id {
            content.accessibilityIdentifier(id)
        } else {
            content
        }
    }
}
