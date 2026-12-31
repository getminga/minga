/// Compiler-checked composition for native sidebars built into the macOS frontend.

import MingaProtocol
import SwiftUI

/// The active leading sidebar derived directly from committed surfaces (`file_tree`, `observatory`, `extension_sidebar`).
public enum ActiveSidebarSlot: Equatable {
    case fileTree
    case structuredList(StructuredListState)

    public static func == (lhs: ActiveSidebarSlot, rhs: ActiveSidebarSlot) -> Bool {
        switch (lhs, rhs) {
        case (.fileTree, .fileTree):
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
        case .structuredList(let state):
            StructuredListView(state: state, sendAction: structuredListAction, availableHeight: 600)
        }
    }

    private var fileTreeAction: ViewActionHandler<FileTreeView.Action>? {
        guard let sendAction else { return nil }
        return { sendAction(.fileTree($0)) }
    }

    private var structuredListAction: ViewActionHandler<StructuredListView.Action>? {
        guard let sendAction else { return nil }
        return { sendAction(.structuredList($0)) }
    }
}

struct StructuredListSidebarHeader: View {
    let state: StructuredListState
    let leadingPadding: CGFloat
    let sendAction: ViewActionHandler<StructuredListView.Action>?
    @Environment(\.themeColors) private var theme

    var body: some View {
        let list = state.list
        let isExtension = list.surface == .extensionSidebar
        let headerToolbar = isExtension
            ? list.controls.filter { $0.kind == .toolbar && Self.toolbarSymbol(for: $0.actionID) != nil }
            : []
        let allToolbarActionIDs = Set(list.controls.filter { $0.kind == .toolbar }.map(\.actionID))
        let actionableHints = list.hints.filter { !$0.actionID.isEmpty && !allToolbarActionIDs.contains($0.actionID) }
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
                            .truncationMode(.tail)
                    }
                }
            }
            .frame(minWidth: 0, alignment: .leading)

            Spacer(minLength: Spacing.xs)

            if !headerToolbar.isEmpty || !actionableHints.isEmpty {
                HStack(spacing: Spacing.xs) {
                    if !headerToolbar.isEmpty {
                        HStack(spacing: 0) {
                            ForEach(Array(headerToolbar.enumerated()), id: \.offset) { _, control in
                                if let symbol = Self.toolbarSymbol(for: control.actionID) {
                                    let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
                                    let isActive = control.flags.contains(.active)
                                    let a11y = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                                    let isFocused = state.focusedKeyboardTarget?.rowID == 0 && state.focusedKeyboardTarget?.actionID == control.actionID
                                    let tip = control.key.isEmpty ? a11y : "\(a11y) (\(control.key))"
                                    Button {
                                        sendAction?(.trigger(surface: list.surface, offer: list.offer, actionID: control.actionID, rowID: 0))
                                    } label: {
                                        Image(systemName: symbol)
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
                        }
                    }

                    ForEach(Array(actionableHints.enumerated()), id: \.offset) { _, hint in
                        let a11y = hint.accessibilityLabel.isEmpty ? hint.label : hint.accessibilityLabel
                        let tip = hint.key.isEmpty ? a11y : "\(a11y) (\(hint.key))"
                        let isFocused = state.focusedKeyboardTarget?.rowID == 0 && state.focusedKeyboardTarget?.actionID == hint.actionID
                        Button {
                            sendAction?(.trigger(surface: list.surface, offer: list.offer, actionID: hint.actionID, rowID: 0))
                        } label: {
                            Group {
                                if hint.key.isEmpty, let symbol = Self.toolbarSymbol(for: hint.actionID) {
                                    Image(systemName: symbol)
                                        .font(Typography.font(.small, weight: .medium))
                                        .foregroundStyle(theme.roleColor(.text).opacity(0.62))
                                        .frame(width: 24, height: 28)
                                } else {
                                    Text(hint.key.isEmpty ? hint.label : hint.key)
                                        .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(hint.key.isEmpty ? theme.roleColor(.text) : theme.accent)
                                        .padding(.horizontal, Spacing.xs)
                                        .padding(.vertical, Spacing.pixel)
                                }
                            }
                            .contentShape(Rectangle())
                            .overlay {
                                if isFocused {
                                    RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(a11y)
                        .help(tip)
                    }
                }
                .layoutPriority(1)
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

    static func toolbarSymbol(for actionID: String) -> String? {
        switch actionID {
        case "toggle_filter": "magnifyingglass"
        case "toggle_projects": "square.grid.2x2"
        case "new_session": "plus"
        case "close": "xmark"
        case "refresh": "arrow.clockwise"
        default: nil
        }
    }
}
