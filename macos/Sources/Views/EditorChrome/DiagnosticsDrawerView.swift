import AppKit
import MingaProtocol
import SwiftUI

/// The real Diagnostics split below the editor. Each control echoes the offer it displays.
public struct DiagnosticsDrawerView: View {
    public enum Action: Equatable, Sendable {
        case close(offer: UInt64)
        case visit(offer: UInt64, row: UInt64)
        case remedy(offer: UInt64, action: Wire.DiagnosticRecovery)
    }

    private let state: DiagnosticsDrawerState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme

    public init(state: DiagnosticsDrawerState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
        self.state = state
        self.sendAction = sendAction
        self.availableHeight = availableHeight
    }

    public var body: some View {
        let drawer = state.drawer
        VStack(spacing: 0) {
            Rectangle()
                .fill(drawer.focused ? theme.accent : theme.chromeSecondaryFg.opacity(0.45))
                .frame(height: Spacing.pixel)
            header(drawer)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Spacing.hairline) {
                        if let empty = drawer.empty {
                            emptyBody(empty, offer: drawer.offer)
                                .padding(.horizontal, Spacing.lg)
                        } else {
                            let locWidth = locationColumnWidth(for: drawer.rows)
                            ForEach(drawer.rows) { row in
                                diagnosticRow(row, offer: drawer.offer, selected: row.id == drawer.selectedID, locationWidth: locWidth)
                                    .id(row.id)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, Spacing.sm)
                }
                .modifier(RetainListDrawerViewport(
                    viewport: state.viewport,
                    key: drawer.offer != 0 ? .diagnostics(offer: drawer.offer, selected: drawer.selectedID,
                                                        emptySelection: drawer.empty?.selected) : nil
                ) {
                    if drawer.selectedID != 0 { proxy.scrollTo(drawer.selectedID) }
                    if let selected = drawer.empty?.selected { proxy.scrollTo(Int(selected)) }
                })
            }
        }
        .frame(height: max(availableHeight * TasksDrawerMetrics.defaultShare, TasksDrawerMetrics.minimumHeight))
        .background(theme.editorBg)
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .allowsHitTesting(drawer.focused)
        .accessibilityLabel(drawer.title)
    }

    private func header(_ drawer: Wire.DiagnosticsDrawer) -> some View {
        HStack(spacing: OutputDrawerMetrics.headerGap) {
            Text(drawer.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.editorFg)
                .anatomyPart("drawer.title", text: drawer.title, font: .emphasis)
                .fixedSize()
            Spacer(minLength: Spacing.md)
            ForEach(drawer.hints, id: \.key) { hint in
                if hint.key == "q" {
                    Button { sendAction?(.close(offer: drawer.offer)) } label: { hintPill(hint) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close Diagnostics")
                        .help("Close Diagnostics (q)")
                } else if drawer.focused {
                    hintPill(hint)
                }
            }
        }
        .padding(.horizontal, Spacing.xl)
        .frame(height: OutputDrawerMetrics.headerHeight)
        .background(theme.editorFg.opacity(OutputDrawerFill.header))
        .anatomyPart("drawer.header")
    }

    private func hintPill(_ hint: Wire.TasksDrawer.Hint) -> some View {
        HStack(spacing: Spacing.sm) {
            Text(hint.key)
                .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.accent)
            Text(hint.label)
                .font(Typography.font(.body))
                .foregroundStyle(theme.editorFg)
        }
        .padding(.horizontal, OutputDrawerMetrics.pillSide)
        .frame(height: OutputDrawerMetrics.pillHeight)
        .background(theme.editorFg.opacity(OutputDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.xl))
        .contentShape(RoundedRectangle(cornerRadius: Radius.xl))
    }

    private func diagnosticRow(_ row: Wire.DiagnosticDrawerRow, offer: UInt64, selected: Bool, locationWidth: CGFloat) -> some View {
        let (symbol, color) = severity(row.severity)
        let marksEdge = row.severity == 1 || row.severity == 2 || selected
        return Button { sendAction?(.visit(offer: offer, row: row.id)) } label: {
            HStack(alignment: .center, spacing: Spacing.lg) {
                Image(systemName: symbol)
                    .font(Typography.font(.title, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: OutputDrawerMetrics.iconWidth)
                    .accessibilityHidden(true)
                Text(row.message)
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.editorFg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .anatomyPart("listRow.title", text: row.message, font: .emphasis)
                Spacer(minLength: Spacing.xl)
                HStack(alignment: .center, spacing: Spacing.lg) {
                    if !row.producer.isEmpty {
                        Text(row.producer)
                            .font(Typography.font(.small))
                            .padding(.horizontal, OutputDrawerMetrics.chipSide)
                            .padding(.vertical, Spacing.hairline)
                            .background(theme.editorFg.opacity(OutputDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.sm))
                    }
                    Text(row.location)
                        .font(Typography.font(.body))
                        .monospacedDigit()
                        .frame(width: locationWidth, alignment: .trailing)
                }
                .foregroundStyle(theme.chromeSecondaryFg)
                .lineLimit(1)
                .layoutPriority(1)
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.vertical, Spacing.sm)
            .frame(minHeight: OutputDrawerMetrics.rowHeight)
            .background {
                ZStack {
                    Rectangle().fill(rowFill(row.severity, color: color))
                    if selected {
                        Rectangle().fill(theme.treeSelectionBg.opacity(OutputDrawerFill.selected))
                    }
                }
            }
            .overlay(alignment: .leading) {
                if marksEdge {
                    Rectangle().fill(color).frame(width: TasksDrawerMetrics.selectionEdgeWidth)
                        .modifier(OptionalAnatomyPart(active: selected, name: "listRow.selection", text: row.message))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .anatomyPart("listRow")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func emptyBody(_ empty: Wire.EmptyList, offer: UInt64) -> some View {
        EmptyListHeader(empty: empty, textColor: theme.editorFg, mutedColor: theme.editorFg)
            .padding(.leading, EmptyStateMetrics.inset)
            .padding(.top, EmptyStateMetrics.inset)
            .padding(.bottom, EmptyStateMetrics.whyToActions)
        EmptyListActions(
            empty: empty, textColor: theme.editorFg, accentColor: theme.editorFg,
            selectionColor: theme.treeSelectionBg.opacity(0.4), selectedTextColor: theme.editorFg,
            showsSelectionEdge: true
        ) { action in
            if let remedy = Wire.DiagnosticRecovery(rawValue: action.id) {
                sendAction?(.remedy(offer: offer, action: remedy))
            }
        }
    }

    private func locationColumnWidth(for rows: [Wire.DiagnosticDrawerRow]) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        return rows.reduce(0) { widest, row in
            max(widest, ceil((row.location as NSString).size(withAttributes: [.font: font]).width))
        }
    }

    private func rowFill(_ severity: UInt8, color: Color) -> Color {
        switch severity {
        case 1, 2: color.opacity(OutputDrawerFill.tint)
        default: theme.editorFg.opacity(OutputDrawerFill.row)
        }
    }

    private func severity(_ severity: UInt8) -> (String, Color) {
        switch severity {
        case 1: ("xmark.octagon.fill", theme.gutterErrorFg)
        case 2: ("exclamationmark.triangle.fill", theme.gutterWarningFg)
        case 3: ("info.circle", theme.chromeSecondaryFg)
        default: ("circle", theme.chromeSecondaryFg)
        }
    }
}

private struct OptionalAnatomyPart: ViewModifier {
    let active: Bool
    let name: String
    let text: String

    func body(content: Content) -> some View {
        if active {
            content.anatomyPart(name, text: text)
        } else {
            content
        }
    }
}
