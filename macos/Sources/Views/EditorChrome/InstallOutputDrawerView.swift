import MingaProtocol
import SwiftUI

/// Show output: `*install <name>*`, one extension's installer output in the split below the editor
/// (docs/design/surfaces.md, "Install output"). The header names the extension and its state, the body is the
/// installer's own lines (the failing one tinted), and the footer offers `r retry` on a failed install and `q close`.
/// Each control echoes the run it displays.
public struct InstallOutputDrawerView: View {
    public enum Action: Equatable, Sendable {
        case close(offer: UInt64)
        case retry(offer: UInt64)
        case select(offer: UInt64, line: UInt32)
    }

    private let state: InstallOutputDrawerState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme

    public init(state: InstallOutputDrawerState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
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
            Rectangle()
                .fill(theme.chromeSecondaryFg.opacity(0.2))
                .frame(height: Spacing.pixel)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: ListDrawerMetrics.monoRowSpacing) {
                        ForEach(drawer.lines) { line in
                            outputLine(line, drawer: drawer).id(line.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, Spacing.sm)
                }
                .onAppear { reveal(drawer, proxy) }
                .onChange(of: RevealKey(drawer)) { reveal(drawer, proxy) }
            }
            Rectangle()
                .fill(theme.chromeSecondaryFg.opacity(0.2))
                .frame(height: Spacing.pixel)
            footer(drawer)
        }
        .frame(height: max(availableHeight * ListDrawerMetrics.defaultShare, ListDrawerMetrics.minimumHeight))
        .background(theme.editorBg)
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(drawer.title) install output")
    }

    /// What decides where the drawer scrolls: the run, its newest line while following, or the cursor.
    private struct RevealKey: Equatable {
        let offer: UInt64
        let target: UInt32

        init(_ drawer: Wire.InstallOutputDrawer) {
            offer = drawer.offer
            target = drawer.follow ? (drawer.lines.last?.id ?? 0) : drawer.cursorID
        }
    }

    private func reveal(_ drawer: Wire.InstallOutputDrawer, _ proxy: ScrollViewProxy) {
        let target = RevealKey(drawer).target
        guard target != 0 else { return }
        proxy.scrollTo(target, anchor: drawer.follow ? .bottom : .center)
    }

    private func header(_ drawer: Wire.InstallOutputDrawer) -> some View {
        HStack(spacing: ListDrawerMetrics.headerGap) {
            Text(drawer.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.editorFg)
                .lineLimit(1)
                .truncationMode(.tail)
                .anatomyPart("drawer.title", text: drawer.title, font: .emphasis)
            if let spine = SpineState(wire: drawer.state) {
                HStack(spacing: Spacing.sm) {
                    StateMark(state: spine)
                        .frame(width: Spacing.md, height: Spacing.md)
                    Text(drawer.stateLabel)
                        .font(Typography.font(.body))
                        .foregroundStyle(spine == .failed ? theme.stateColor(spine) : theme.chromeSecondaryFg)
                        .lineLimit(1)
                }
                .anatomyPart("drawer.state", text: drawer.stateLabel)
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: Spacing.md)
        }
        .listDrawerHeader(surfaceFg: theme.editorFg)
    }

    private func footer(_ drawer: Wire.InstallOutputDrawer) -> some View {
        HStack(spacing: ListDrawerMetrics.headerGap) {
            Text(drawer.footer)
                .font(Typography.font(.body))
                .foregroundStyle(theme.chromeSecondaryFg)
                .lineLimit(1)
                .anatomyPart("drawer.footer", text: drawer.footer, font: .body)
            Spacer(minLength: Spacing.md)
            ForEach(drawer.hints, id: \.key) { hint in
                Button { hintAction(hint.key, offer: drawer.offer).map { sendAction?($0) } } label: {
                    // The board draws the footer's keys as plain text: the key in the accent, then its word.
                    HStack(spacing: Spacing.xs) {
                        Text(hint.key)
                            .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                            .foregroundStyle(theme.accent)
                        Text(hint.label)
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.chromeSecondaryFg)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(hint.key == "r" ? "Retry the install" : "Close install output")
                .help(hint.key == "r" ? "Retry the install (r)" : "Close install output (q)")
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, ListDrawerMetrics.sideInset)
        .frame(maxWidth: .infinity, minHeight: ListDrawerMetrics.rowHeight, alignment: .leading)
        .anatomyPart("drawer.hints")
    }

    private func hintAction(_ key: String, offer: UInt64) -> Action? {
        switch key {
        case "r": .retry(offer: offer)
        case "q": .close(offer: offer)
        default: nil
        }
    }

    private func outputLine(_ line: Wire.InstallOutputLine, drawer: Wire.InstallOutputDrawer) -> some View {
        let failing = line.id == drawer.failingID
        let cursor = drawer.focused && line.id == drawer.cursorID && !failing
        let failed = theme.stateColor(.failed)
        return Button { sendAction?(.select(offer: drawer.offer, line: line.id)) } label: {
            Text(line.text.isEmpty ? " " : line.text)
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
                            .anatomyPart("output.failing", text: line.text)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .anatomyPart("output.body", text: line.text, font: .body)
        .accessibilityLabel(line.text)
        .accessibilityValue(failing ? "failing line" : "")
        .accessibilityAddTraits(drawer.cursorID == line.id ? .isSelected : [])
    }
}
