import AppKit
import MingaProtocol
import SwiftUI

/// Native drawer view rendering any committed `Wire.StructuredList` purely from semantic fields and flags.
public struct StructuredListView: View {
    public enum Action: Equatable, Sendable {
        case trigger(surface: Wire.StructuredListSurface, offer: UInt64, actionID: String, rowID: UInt64)
    }

    private let state: StructuredListState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme

    public init(state: StructuredListState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
        self.state = state
        self.sendAction = sendAction
        self.availableHeight = availableHeight
    }

    public var body: some View {
        let list = state.list
        let allowsHits = !list.flags.contains(.requiresFocusForHitTesting) || list.focused
        VStack(spacing: 0) {
            Rectangle()
                .fill(list.focused ? theme.accent : theme.chromeSecondaryFg.opacity(0.45))
                .frame(height: Spacing.pixel)
            header(list)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: ListDrawerMetrics.rowGap) {
                        if let empty = list.empty {
                            emptyBody(empty, list: list)
                                .padding(.horizontal, Spacing.lg)
                        } else {
                            let metaWidth = metaColumnWidth(for: list.rows)
                            ForEach(list.rows) { row in
                                listRow(row, list: list, metaWidth: metaWidth)
                                    .id(row.id)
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
        .frame(height: max(availableHeight * ListDrawerMetrics.defaultShare, ListDrawerMetrics.minimumHeight))
        .background(theme.editorBg)
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .allowsHitTesting(allowsHits)
        .accessibilityLabel(list.title)
    }

    private func header(_ list: Wire.StructuredList) -> some View {
        let hasTruncatingTitle = list.flags.contains(.showCurrentArrow)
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
            Spacer(minLength: Spacing.md)
            ForEach(list.hints, id: \.key) { hint in
                if !hint.actionID.isEmpty {
                    let label = hint.accessibilityLabel.isEmpty ? hint.label : hint.accessibilityLabel
                    Button {
                        sendAction?(.trigger(surface: list.surface, offer: list.offer, actionID: hint.actionID, rowID: 0))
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

    private func listRow(_ row: Wire.StructuredListRow, list: Wire.StructuredList, metaWidth: CGFloat) -> some View {
        let showCurrentArrow = list.flags.contains(.showCurrentArrow)
        let isCurrent = showCurrentArrow && row.id == list.currentID
        let isSelected = (!list.flags.contains(.selectionOnlyWhenFocused) || list.focused) && row.id == list.selectedID
        let color = toneColor(row.tone)
        let marksEdge = row.flags.contains(.edgeMark) || isSelected
        let edgeColor = row.tone == .none ? theme.accent : color
        let useRowA11y = !row.subtitle.isEmpty || showCurrentArrow
        let accessibilityLbl = row.subtitle.isEmpty ? row.title : "\(row.title), \(row.subtitle)"
        let accessibilityVal = isCurrent ? "current" : ""

        return Button {
            sendAction?(.trigger(surface: list.surface, offer: list.offer, actionID: "visit", rowID: row.id))
        } label: {
            HStack(alignment: .center, spacing: Spacing.lg) {
                leadingMark(row: row, showCurrentArrow: showCurrentArrow, isCurrent: isCurrent, color: color)
                Text(row.title)
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(row.flags.contains(.titleAccent) ? theme.accent : theme.editorFg)
                    .lineLimit(1)
                    .truncationMode(row.flags.contains(.titleTruncateHead) ? .head : .tail)
                    .anatomyPart("listRow.title", text: row.title, font: .emphasis)
                if !row.subtitle.isEmpty {
                    Text(row.subtitle)
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.chromeSecondaryFg)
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
                                .background(theme.editorFg.opacity(ListDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.sm))
                        }
                        if !row.meta.isEmpty {
                            Text(row.meta)
                                .font(Typography.font(.body))
                                .monospacedDigit()
                                .frame(width: metaWidth, alignment: .trailing)
                        }
                    }
                    .foregroundStyle(theme.chromeSecondaryFg)
                    .lineLimit(1)
                    .layoutPriority(1)
                }
            }
            .padding(.horizontal, ListDrawerMetrics.sideInset)
            .padding(.vertical, Spacing.sm)
            .frame(minHeight: ListDrawerMetrics.rowHeight)
            .background {
                ZStack {
                    Rectangle().fill(row.flags.contains(.tinted) ? color.opacity(ListDrawerFill.tint) : theme.editorFg.opacity(ListDrawerFill.row))
                    if isSelected {
                        Rectangle().fill(theme.treeSelectionBg.opacity(ListDrawerFill.selected))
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .anatomyPart("listRow")
        .modifier(OptionalRowAccessibility(enabled: useRowA11y, label: accessibilityLbl, value: accessibilityVal))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
            sendAction?(.trigger(surface: list.surface, offer: list.offer, actionID: action.id, rowID: 0))
        }
    }

    private func metaColumnWidth(for rows: [Wire.StructuredListRow]) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        return rows.reduce(0) { widest, row in
            guard !row.meta.isEmpty else { return widest }
            return max(widest, ceil((row.meta as NSString).size(withAttributes: [.font: font]).width))
        }
    }

    private func toneColor(_ tone: Wire.StructuredListTone) -> Color {
        switch tone {
        case .error: theme.gutterErrorFg
        case .warning: theme.gutterWarningFg
        case .accent: theme.accent
        case .none, .info, .hint: theme.chromeSecondaryFg
        }
    }

    private func glyphSymbol(_ glyph: Wire.StructuredListGlyph) -> String? {
        switch glyph {
        case .none, .currentArrow: nil
        case .error: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle"
        case .hint: "circle"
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
