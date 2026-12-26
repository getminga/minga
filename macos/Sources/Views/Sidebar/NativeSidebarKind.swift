/// Compiler-checked composition for native sidebars built into the macOS frontend.

import MingaProtocol
import SwiftUI

/// The active leading sidebar derived directly from committed surfaces (`file_tree`, `git_status`, `observatory`, `extension_sidebar`).
public enum ActiveSidebarSlot: Equatable {
    case fileTree
    case gitStatus
    case structuredList(StructuredListState)

    public static func == (lhs: ActiveSidebarSlot, rhs: ActiveSidebarSlot) -> Bool {
        switch (lhs, rhs) {
        case (.fileTree, .fileTree), (.gitStatus, .gitStatus):
            true
        case (.structuredList(let a), .structuredList(let b)):
            a === b && a.list.surface == b.list.surface && a.list.instanceID == b.list.instanceID
        default:
            false
        }
    }

    /// Preferred column width in points for this sidebar slot.
    public func preferredWidth(fileTreeColumns: Int) -> CGFloat {
        switch self {
        case .fileTree:
            return max(SidebarSizing.defaultWidth, CGFloat(fileTreeColumns) * SidebarSizing.columnWidth)
        case .gitStatus:
            return SidebarSizing.defaultWidth
        case .structuredList(let state):
            if state.list.surface == .observatory {
                return 52 * SidebarSizing.columnWidth
            }
            if state.list.surface == .extensionSidebar {
                return 36 * SidebarSizing.columnWidth
            }
            return SidebarSizing.defaultWidth
        }
    }
}

/// The fixed native sidebar implementations understood by the macOS frontend.
public enum NativeSidebarKind: Equatable {
    case fileTree
    case gitStatus
    case observatory
    case unsupported(String)

    /// Parses the semantic sidebar kind supplied by the BEAM while preserving unsupported identities.
    public init(_ semanticKind: String) {
        switch semanticKind {
        case "file_tree": self = .fileTree
        case "git_status": self = .gitStatus
        case "observatory": self = .observatory
        default: self = .unsupported(semanticKind)
        }
    }

    /// The original wire value used for warnings and fallback identity.
    public var wireValue: String {
        switch self {
        case .fileTree: "file_tree"
        case .gitStatus: "git_status"
        case .observatory: "observatory"
        case let .unsupported(semanticKind): semanticKind
        }
    }

    /// Whether this frontend has a compiled-in view for the kind.
    public var isSupported: Bool {
        switch self {
        case .fileTree, .gitStatus, .observatory: true
        case .unsupported: false
        }
    }
}

struct NativeSidebarHeader: View {
    let input: ShellHostInput
    let slot: ActiveSidebarSlot
    let sendAction: ViewActionHandler<SidebarContainer.Action>?
    let projectName: String
    let gitBranch: String
    let leadingPadding: CGFloat

    @ViewBuilder
    var body: some View {
        switch slot {
        case .fileTree:
            FileTreeHeaderView(
                fileTreeState: input.fileTreeState,
                sendAction: headerAction,
                branchName: gitBranch,
                leadingPadding: leadingPadding
            )
        case .gitStatus:
            GitStatusHeaderView(
                state: input.gitStatusState,
                projectName: projectName,
                leadingPadding: leadingPadding,
                sendAction: gitStatusAction
            )
        case .structuredList(let state):
            StructuredListSidebarHeader(
                state: state,
                leadingPadding: leadingPadding,
                sendAction: structuredListAction
            )
        }
    }

    private var headerAction: ViewActionHandler<FileTreeHeaderView.Action>? {
        guard let sendAction else { return nil }
        return { sendAction(.fileTreeHeader($0)) }
    }

    private var gitStatusAction: ViewActionHandler<GitStatusView.Action>? {
        guard let sendAction else { return nil }
        return { sendAction(.gitStatus($0)) }
    }

    private var structuredListAction: ViewActionHandler<StructuredListView.Action>? {
        guard let sendAction else { return nil }
        return { sendAction(.structuredList($0)) }
    }
}

struct NativeSidebarBody: View {
    let input: ShellHostInput
    let slot: ActiveSidebarSlot
    let sendAction: ViewActionHandler<SidebarContainer.Action>?
    let frameProbe: ContentViewFrameProbe?

    @ViewBuilder
    var body: some View {
        switch slot {
        case .fileTree:
            FileTreeView(fileTreeState: input.fileTreeState, sendAction: fileTreeAction)
                .background {
                    if let frameProbe {
                        frameProbe.makeView(
                            .fileTree,
                            input.fileTreeState.entries.first(where: \.isSelected)?.name ?? "",
                            input.fileTreeState
                        )
                    }
                }
        case .gitStatus:
            GitStatusView(state: input.gitStatusState, sendAction: gitStatusAction)
        case .structuredList(let state):
            StructuredListView(state: state, sendAction: structuredListAction, availableHeight: 600)
        }
    }

    private var fileTreeAction: ViewActionHandler<FileTreeView.Action>? {
        guard let sendAction else { return nil }
        return { sendAction(.fileTree($0)) }
    }

    private var gitStatusAction: ViewActionHandler<GitStatusView.Action>? {
        guard let sendAction else { return nil }
        return { sendAction(.gitStatus($0)) }
    }

    private var structuredListAction: ViewActionHandler<StructuredListView.Action>? {
        guard let sendAction else { return nil }
        return { sendAction(.structuredList($0)) }
    }
}

private struct StructuredListSidebarHeader: View {
    let state: StructuredListState
    let leadingPadding: CGFloat
    let sendAction: ViewActionHandler<StructuredListView.Action>?
    @Environment(\.themeColors) private var theme

    var body: some View {
        let list = state.list
        let isExtension = list.surface == .extensionSidebar
        let toolbar = list.controls.filter { $0.kind == .toolbar }
        let icon = isExtension ? "folder" : "network"

        HStack(spacing: Spacing.xs) {
            HStack(spacing: Spacing.sm) {
                Image(systemName: icon)
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(isExtension ? theme.roleColor(.focus) : theme.treeDirFg.opacity(0.85))
                    .accessibilityHidden(true)

                HStack(spacing: Spacing.xs) {
                    Text(list.title)
                        .font(Typography.font(.body, weight: isExtension ? .medium : .semibold))
                        .foregroundStyle(theme.roleColor(.text))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isExtension && !list.subtitle.isEmpty {
                        Text(list.subtitle)
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                }
            }
            .frame(minWidth: 0, alignment: .leading)

            Spacer(minLength: Spacing.xs)

            if isExtension && !toolbar.isEmpty {
                HStack(spacing: 0) {
                    ForEach(Array(toolbar.enumerated()), id: \.offset) { _, control in
                        let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
                        let isActive = control.flags.contains(.active)
                        let a11y = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                        let isFocused = state.focusedKeyboardTarget?.rowID == 0 && state.focusedKeyboardTarget?.actionID == control.actionID
                        let tip = control.key.isEmpty ? a11y : "\(a11y) (\(control.key))"
                        Button {
                            sendAction?(.trigger(surface: list.surface, offer: list.offer, actionID: control.actionID, rowID: 0))
                        } label: {
                            Image(systemName: Self.toolbarSymbol(for: control.actionID))
                                .font(Typography.font(.small, weight: .medium))
                                .foregroundStyle(
                                    isDisabled
                                        ? theme.roleColor(.textMuted).opacity(0.35)
                                        : (isActive ? theme.roleColor(.focus) : theme.roleColor(.text).opacity(0.62))
                                )
                                .frame(width: 24, height: 28)
                                .contentShape(Rectangle())
                                .overlay {
                                    if isFocused {
                                        RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.roleColor(.focus), lineWidth: 1)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .disabled(isDisabled)
                        .accessibilityLabel(a11y)
                        .help(tip)
                    }
                }
            } else {
                ForEach(list.hints, id: \.key) { hint in
                    if !hint.actionID.isEmpty {
                        let a11y = hint.accessibilityLabel.isEmpty ? hint.label : hint.accessibilityLabel
                        let isFocused = state.focusedKeyboardTarget?.rowID == 0 && state.focusedKeyboardTarget?.actionID == hint.actionID
                        Button {
                            sendAction?(.trigger(surface: list.surface, offer: list.offer, actionID: hint.actionID, rowID: 0))
                        } label: {
                            Text(hint.key)
                                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.accent)
                                .padding(.horizontal, Spacing.xs)
                                .padding(.vertical, Spacing.pixel)
                                .overlay {
                                    if isFocused {
                                        RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(a11y)
                        .help("\(a11y) (\(hint.key))")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.leading, leadingPadding)
        .padding(.trailing, isExtension ? Spacing.sm : Spacing.lg)
        .background(headerBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(list.focused ? theme.roleColor(.minga) : theme.treeSeparatorFg.opacity(0.25))
                .frame(height: list.focused ? 2 : Spacing.pixel)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(list.title)
    }

    @ViewBuilder
    private var headerBackground: some View {
        if state.list.surface == .extensionSidebar && state.list.focused {
            ZStack {
                theme.roleColor(.surface)
                theme.roleColor(.surfaceBar).opacity(PaneHeaderMetrics.focusedSurfaceBarTintOpacity)
            }
        } else {
            Color.clear
        }
    }

    private static func toolbarSymbol(for actionID: String) -> String {
        switch actionID {
        case "toggle_filter": "magnifyingglass"
        case "toggle_projects": "square.grid.2x2"
        case "new_session": "plus"
        case "close": "xmark"
        case "refresh": "arrow.clockwise"
        default: "ellipsis"
        }
    }
}
