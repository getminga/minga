import MingaProtocol
import SwiftUI

/// The `*quickfix*` split below the editor. It stays on screen after a jump, so its rows answer clicks without the keyboard.
/// Each control echoes the list it displays.
public struct QuickfixDrawerView: View {
    public enum Action: Equatable, Sendable {
        case close(offer: UInt64)
        case visit(offer: UInt64, row: UInt32)
    }

    private let state: QuickfixDrawerState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme

    public init(state: QuickfixDrawerState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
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
                    LazyVStack(alignment: .leading, spacing: ListDrawerMetrics.rowGap) {
                        ForEach(drawer.rows) { row in
                            quickfixRow(
                                row, offer: drawer.offer,
                                selected: drawer.focused && row.id == drawer.selectedID,
                                current: row.id == drawer.currentID
                            )
                            .id(row.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, Spacing.sm)
                }
                .modifier(RetainListDrawerViewport(
                    viewport: state.viewport,
                    key: drawer.offer != 0 ? .quickfix(offer: drawer.offer, selected: drawer.selectedID) : nil
                ) {
                    if drawer.selectedID != 0 { proxy.scrollTo(drawer.selectedID) }
                })
            }
        }
        .frame(height: max(availableHeight * ListDrawerMetrics.defaultShare, ListDrawerMetrics.minimumHeight))
        .background(theme.editorBg)
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(drawer.title)
    }

    private func header(_ drawer: Wire.QuickfixDrawer) -> some View {
        HStack(spacing: ListDrawerMetrics.headerGap) {
            Text(drawer.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.editorFg)
                .lineLimit(1)
                .truncationMode(.tail)
                .anatomyPart("drawer.title", text: drawer.title, font: .emphasis)
            Spacer(minLength: Spacing.md)
            ForEach(drawer.hints, id: \.key) { hint in
                if hint.key == "q" {
                    Button { sendAction?(.close(offer: drawer.offer)) } label: {
                        ListDrawerHintPill(key: hint.key, label: hint.label)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close Quickfix")
                    .help("Close Quickfix (q)")
                } else {
                    ListDrawerHintPill(key: hint.key, label: hint.label)
                }
            }
            .layoutPriority(1)
        }
        .listDrawerHeader(surfaceFg: theme.editorFg)
    }

    private func quickfixRow(_ row: Wire.QuickfixDrawerRow, offer: UInt64, selected: Bool, current: Bool) -> some View {
        let currentMark = current ? "→" : ""
        let accessibilityLbl = row.text.isEmpty ? row.location : "\(row.location), \(row.text)"
        let accessibilityVal = current ? "current" : ""
        let selectedTraits: AccessibilityTraits = selected ? .isSelected : []

        return Button { sendAction?(.visit(offer: offer, row: row.id)) } label: {
            HStack(alignment: .center, spacing: Spacing.lg) {
                Text(currentMark)
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .frame(width: ListDrawerMetrics.iconWidth)
                    .accessibilityHidden(true)
                Text(row.location)
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.accent)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .anatomyPart("listRow.title", text: row.location, font: .emphasis)
                if !row.text.isEmpty {
                    Text(row.text)
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.chromeSecondaryFg)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: Spacing.xl)
            }
            .padding(.horizontal, ListDrawerMetrics.sideInset)
            .padding(.vertical, Spacing.sm)
            .frame(minHeight: ListDrawerMetrics.rowHeight)
            .background {
                ZStack {
                    Rectangle().fill(theme.editorFg.opacity(ListDrawerFill.row))
                    if selected {
                        Rectangle().fill(theme.treeSelectionBg.opacity(ListDrawerFill.selected))
                    }
                }
            }
            .overlay(alignment: .leading) {
                if selected {
                    Rectangle().fill(theme.accent).frame(width: ListDrawerMetrics.selectionEdgeWidth)
                        .anatomyPart("listRow.selection", text: row.location)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .anatomyPart("listRow")
        .accessibilityLabel(accessibilityLbl)
        .accessibilityValue(accessibilityVal)
        .accessibilityAddTraits(selectedTraits)
    }
}
