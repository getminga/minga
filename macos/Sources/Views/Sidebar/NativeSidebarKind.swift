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
            max(SidebarSizing.defaultWidth, CGFloat(fileTreeColumns) * SidebarSizing.columnWidth)
        case .gitStatus:
            SidebarSizing.defaultWidth
        case .structuredList(let state):
            state.list.surface == .observatory ? 52 * SidebarSizing.columnWidth : SidebarSizing.defaultWidth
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
        let icon = list.surface == .observatory ? "network" : "sidebar.left"
        HStack(spacing: Spacing.md) {
            Image(systemName: icon)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.treeDirFg.opacity(0.85))
                .accessibilityHidden(true)

            HStack(spacing: Spacing.xs) {
                Text(list.title)
                    .font(Typography.font(.body, weight: .semibold))
                    .foregroundStyle(theme.tabActiveFg.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                if list.surface == .extensionSidebar && !list.subtitle.isEmpty {
                    Text(list.subtitle)
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: Spacing.sm)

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
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, leadingPadding)
        .padding(.trailing, Spacing.lg)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(list.title)
    }
}
