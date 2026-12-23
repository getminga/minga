import MingaProtocol
import SwiftUI

/// Show output: one extension's installer output in a drawer below the editor (docs/design/surfaces.md, "Extensions";
/// docs/GUI_PROTOCOL.md 0xBA). The header names the extension and its stage, the body is the installer's own lines (the
/// failing one marked), and the footer shows the BEAM's caption and hints. Each control echoes the run it displays. The
/// drawer is not a text buffer: its text cannot be selected, and `y` copies the selected line through the BEAM.
public struct InstallOutputDrawerView: View {
    public enum Action: Equatable, Sendable {
        case close(offer: UInt64)
        case retry(offer: UInt64)
        case select(offer: UInt64, line: UInt32)
    }

    private typealias Drawer = InstallOutputDrawerState.Presentation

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
        if let drawer = state.presentation { drawerBody(drawer) }
    }

    private func drawerBody(_ drawer: Drawer) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(drawer.focused ? theme.accent : theme.chromeSecondaryFg.opacity(0.45))
                .frame(height: Spacing.pixel)
            header(drawer)
            Rectangle()
                .fill(theme.chromeSecondaryFg.opacity(0.2))
                .frame(height: Spacing.pixel)
            // Lines are read from the committed snapshot; only the lines the lazy stack draws read their text.
            let lines = state.lines
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: ListDrawerMetrics.monoRowSpacing) {
                        ForEach(lines.refs) { ref in
                            outputLine(lines[ref.index], drawer: drawer).id(ref.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, Spacing.sm)
                    .modernOverlayScrollbars()
                }
                .onAppear { reveal(RevealKey(drawer, newest: lines.lastID), drawer, proxy) }
                .onChange(of: RevealKey(drawer, newest: lines.lastID)) { _, key in reveal(key, drawer, proxy) }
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
        .textSelection(.disabled)
        .accessibilityLabel("\(drawer.name) install output")
    }

    /// What decides where the drawer scrolls: while following, the newest line (so each append brings it back); otherwise
    /// the selected line, only when it changes, so the user's own scroll offset stays.
    private struct RevealKey: Equatable {
        let offer: UInt64
        let target: UInt32

        init(_ drawer: Drawer, newest: UInt32?) {
            offer = drawer.offer
            target = drawer.follow ? (newest ?? 0) : drawer.selectedID
        }
    }

    private func reveal(_ key: RevealKey, _ drawer: Drawer, _ proxy: ScrollViewProxy) {
        guard key.target != 0 else { return }
        proxy.scrollTo(key.target, anchor: drawer.follow ? .bottom : .center)
    }

    /// The mark beside the stage word: hollow for waiting, the orbit in the waiting colour while it runs, the done dot
    /// for ready and the failed mark for failed, as the extensions list draws them.
    private struct StageMark {
        let spine: SpineState
        let running: Bool

        init(_ stage: Drawer.Stage) {
            switch stage {
            case .waiting: spine = .waiting; running = false
            case .resolving, .downloading, .compiling: spine = .working; running = true
            case .ready: spine = .done; running = false
            case .failed: spine = .failed; running = false
            }
        }
    }

    private func header(_ drawer: Drawer) -> some View {
        HStack(spacing: ListDrawerMetrics.headerGap) {
            Text(drawer.name)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.editorFg)
                .lineLimit(1)
                .truncationMode(.tail)
                .anatomyPart("drawer.title", text: drawer.name, font: .emphasis)
            let mark = StageMark(drawer.stage)
            HStack(spacing: Spacing.sm) {
                StateMark(state: mark.spine, color: mark.running ? theme.stateColor(.waiting) : nil)
                    .frame(width: Spacing.md, height: Spacing.md)
                Text(drawer.stageLabel)
                    .font(Typography.font(.body))
                    .foregroundStyle(mark.spine == .failed ? theme.stateColor(.failed) : theme.chromeSecondaryFg)
                    .lineLimit(1)
            }
            .anatomyPart("drawer.state", text: drawer.stageLabel)
            .accessibilityElement(children: .combine)
            Spacer(minLength: Spacing.md)
        }
        .listDrawerHeader(surfaceFg: theme.editorFg)
    }

    private func footer(_ drawer: Drawer) -> some View {
        HStack(spacing: ListDrawerMetrics.headerGap) {
            Text(drawer.caption)
                .font(Typography.font(.body))
                .foregroundStyle(theme.chromeSecondaryFg)
                .lineLimit(1)
                .anatomyPart("drawer.footer", text: drawer.caption, font: .body)
            Spacer(minLength: Spacing.md)
            ForEach(drawer.hints, id: \.action) { hint in
                Button { sendAction?(hintAction(hint.action, offer: drawer.offer)) } label: {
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
                .accessibilityLabel(hint.action == .retry ? "Retry the install" : "Close install output")
                .help(hint.action == .retry ? "Retry the install (\(hint.key))" : "Close install output (\(hint.key))")
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, ListDrawerMetrics.sideInset)
        .frame(maxWidth: .infinity, minHeight: ListDrawerMetrics.rowHeight, alignment: .leading)
        .anatomyPart("drawer.hints")
    }

    private func hintAction(_ action: Drawer.Hint.Action, offer: UInt64) -> Action {
        switch action {
        case .retry: .retry(offer: offer)
        case .close: .close(offer: offer)
        }
    }

    private func outputLine(_ line: InstallOutputDrawerState.Line, drawer: Drawer) -> some View {
        let failing = line.id == drawer.markedID
        let cursor = drawer.focused && line.id == drawer.selectedID && !failing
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
        .accessibilityAddTraits(drawer.selectedID == line.id ? .isSelected : [])
    }
}
