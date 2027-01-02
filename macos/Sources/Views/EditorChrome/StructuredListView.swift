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

    private static let extensionMarkSlotWidth: CGFloat = 18

    private let state: StructuredListState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme
    @Environment(\.editorFocusPolicy) private var focusPolicy
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.motionPaused) private var motionPaused
    @GestureState private var resizeTranslation: CGFloat = 0
    @State private var queryDraft: String = ""
    @State private var pendingQueryDraft: String?
    @State private var lastSentQueryOffer: UInt64 = 0
    @State private var draftFilterOffer: UInt64?
    @State private var lastAppliedExternalQuery: String?
    @State private var hoveredRowID: UInt64?

    public init(
        state: StructuredListState,
        sendAction: ViewActionHandler<Action>?,
        availableHeight: CGFloat,
        initialHoveredRowID: UInt64? = nil
    ) {
        self.state = state
        self.sendAction = sendAction
        self.availableHeight = availableHeight
        _hoveredRowID = State(initialValue: initialHoveredRowID)
    }

    public var body: some View {
        let list = state.list
        Group {
            if let focusKind = Self.sidebarFocusKind(for: list.placement) {
                sidebarBody(list, focusKind: focusKind)
                    .allowsHitTesting(!list.flags.contains(.requiresFocusForHitTesting) || list.focused)
            } else if list.placement == Wire.StructuredListPlacement.strip.rawValue {
                stripBody(list)
            } else {
                drawerBody(list)
            }
        }
        .onChange(of: list.instanceID) { _, _ in hoveredRowID = nil }
        .onChange(of: list.offer) { _, _ in hoveredRowID = nil }
        .onDisappear { hoveredRowID = nil }
    }

    private func drawerBody(_ list: Wire.StructuredList) -> some View {
        let isInstallLog = list.surface == .installOutput
        let accessibilityLabel: String = if isInstallLog {
            "\(list.title) install output"
        } else if list.surface == .quickfix && !list.subtitle.isEmpty {
            "\(list.title), \(list.subtitle)"
        } else {
            list.title
        }
        let allowsHits = !list.flags.contains(.requiresFocusForHitTesting) || list.focused
        let isResizable = list.flags.contains(.resizable) && (10...60).contains(list.heightPercent)
        let targetHeight = isResizable
            ? Self.height(percent: list.heightPercent, available: availableHeight)
            : max(availableHeight * ListDrawerMetrics.defaultShare, ListDrawerMetrics.minimumHeight)
        let displayedHeight = isResizable
            ? Self.clamp(targetHeight - resizeTranslation, available: availableHeight)
            : targetHeight

        return VStack(spacing: 0) {
            if isResizable {
                resizeHandle(list, height: targetHeight)
            } else {
                Rectangle()
                    .fill(list.focused ? theme.roleColor(.focus) : theme.roleColor(.border).opacity(0.55))
                    .frame(height: Spacing.pixel)
            }

            if !list.controls.filter({ ($0.kind == .filter && $0.actionID != "set_query") || $0.kind == .toolbar }).isEmpty {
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

            if let queryControl = list.controls.first(where: { $0.kind == .filter && $0.actionID == "set_query" }),
               queryControl.flags.contains(.active) || !queryControl.value.isEmpty || list.surface == .snapshotDrawer {
                queryFilterBar(queryControl, list: list)
                    .padding(.horizontal, ListDrawerMetrics.sideInset)
                    .padding(.vertical, Spacing.xs)
                    .background(theme.roleColor(.surfaceBar))
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(theme.roleColor(.border).opacity(0.28))
                            .frame(height: Spacing.pixel)
                    }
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
        .accessibilityLabel(accessibilityLabel)
        .modifier(OptionalAccessibilityIdentifier(id: list.surface == .output ? "output-drawer" : nil))
    }

    // MARK: - Sidebar placement (`observatory`, `extension_sidebar`)

    private func sidebarBody(_ list: Wire.StructuredList, focusKind: NativePanelFocusKind) -> some View {
        let queryControl = list.controls.first { $0.kind == .filter && $0.actionID == "set_query" }
        let filters = list.controls.filter { $0.kind == .filter && $0.actionID != "set_query" }
        let toolbar = list.controls.filter { $0.kind == .toolbar }
        let subbarToolbar = list.surface == .extensionSidebar
            ? toolbar.filter { StructuredListSidebarHeader.toolbarSymbol(for: $0.actionID) == nil }
            : toolbar
        let footerControls = list.controls.filter { $0.kind == .footer }
        let showHeaderSubbar = list.surface == .extensionSidebar
            ? (!subbarToolbar.isEmpty || !list.statusLabel.isEmpty)
            : (!list.subtitle.isEmpty || !list.statusLabel.isEmpty || !toolbar.isEmpty)

        return VStack(spacing: 0) {
            if showHeaderSubbar {
                HStack(spacing: Spacing.sm) {
                    if list.surface != .extensionSidebar && !list.subtitle.isEmpty {
                        Label(list.subtitle, systemImage: list.surface == .observatory ? "memorychip" : "sidebar.left")
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.treeMutedFg)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Spacing.sm)
                    ForEach(Array(subbarToolbar.enumerated()), id: \.offset) { _, control in
                        let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
                        Button {
                            emit(actionID: control.actionID, rowID: 0, from: list)
                        } label: {
                            Text(control.label)
                                .font(Typography.font(.small, weight: .semibold))
                                .foregroundStyle(isDisabled ? theme.treeMutedFg.opacity(0.45) : theme.accent)
                                .padding(.horizontal, Spacing.xs)
                                .padding(.vertical, Spacing.pixel)
                                .overlay {
                                    if isFocused(rowID: 0, actionID: control.actionID) {
                                        RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .disabled(isDisabled)
                        .accessibilityLabel(control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel)
                    }
                    if !list.statusLabel.isEmpty {
                        Text(list.statusLabel)
                            .font(Typography.font(.body, weight: .medium).monospacedDigit())
                            .foregroundStyle(theme.treeMutedFg)
                            .padding(.horizontal, Spacing.sm)
                            .padding(.vertical, Spacing.pixel)
                            .background(theme.treeFg.opacity(0.06), in: Capsule())
                    }
                }
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.sm)
                .background(theme.treeFg.opacity(0.045))
            }

            if let queryControl, queryControl.flags.contains(.active) || !queryControl.value.isEmpty {
                queryFilterBar(queryControl, list: list)
                    .padding(.horizontal, Spacing.lg)
                    .padding(.top, Spacing.sm)
            }

            if !filters.isEmpty {
                if list.surface == .extensionSidebar {
                    extensionScopeTabs(filters, list: list)
                } else {
                    ScrollViewReader { filterProxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: Spacing.xs) {
                                ForEach(Array(filters.enumerated()), id: \.offset) { _, control in
                                    let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
                                    let isActive = control.flags.contains(.active)
                                    let display = control.value.isEmpty ? control.label : "\(control.label) \(control.value)"
                                    let filterID = "filter:\(control.actionID)"
                                    Button {
                                        emit(actionID: control.actionID, rowID: 0, from: list)
                                    } label: {
                                        Text(display)
                                            .font(Typography.font(.small, weight: isActive ? .semibold : .medium))
                                            .foregroundStyle(isDisabled ? theme.treeMutedFg.opacity(0.45) : (isActive ? theme.accent : theme.treeFg))
                                            .padding(.horizontal, Spacing.sm)
                                            .padding(.vertical, Spacing.pixel)
                                            .background(
                                                isActive ? theme.accent.opacity(0.14) : theme.treeFg.opacity(0.06),
                                                in: RoundedRectangle(cornerRadius: Radius.sm)
                                            )
                                            .overlay {
                                                if isFocused(rowID: 0, actionID: control.actionID) {
                                                    RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                                                }
                                            }
                                    }
                                    .id(filterID)
                                    .buttonStyle(.plain)
                                    .disabled(isDisabled)
                                    .accessibilityLabel(control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel)
                                    .accessibilityValue(control.value)
                                }
                            }
                            .padding(.horizontal, Spacing.lg)
                            .padding(.vertical, Spacing.xs)
                        }
                        .onChange(of: state.focusedKeyboardTarget) { _, target in
                            guard let target, target.rowID == 0, target.stableID.hasPrefix("filter:") else { return }
                            state.lastScrolledControlID = target.stableID
                            filterProxy.scrollTo(target.stableID, anchor: .center)
                        }
                        .onAppear {
                            if let target = state.focusedKeyboardTarget, target.rowID == 0, target.stableID.hasPrefix("filter:") {
                                state.lastScrolledControlID = target.stableID
                                filterProxy.scrollTo(target.stableID, anchor: .center)
                            }
                        }
                    }
                    .background(theme.treeFg.opacity(0.03))
                }
            }

            if let banner = list.banner, banner.id != 0 {
                Button {
                    emit(actionID: banner.actionID, rowID: 0, from: list)
                } label: {
                    HStack(spacing: Spacing.sm) {
                        Text(banner.message)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.text))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: Spacing.xs)
                        if !banner.actionLabel.isEmpty {
                            Text(banner.actionLabel)
                                .font(Typography.font(.small, weight: .semibold))
                                .foregroundStyle(theme.roleColor(.needsYou))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, Spacing.md)
                    .padding(.vertical, Spacing.sm)
                    .background(theme.roleColor(.needsYou).opacity(0.09), in: RoundedRectangle(cornerRadius: Radius.md))
                    .overlay {
                        RoundedRectangle(cornerRadius: Radius.md)
                            .strokeBorder(theme.roleColor(.needsYou).opacity(0.32), lineWidth: Spacing.pixel)
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Spacing.md)
                .padding(.top, Spacing.sm)
            }

            if list.status == .loading && state.rows.isEmpty {
                Text(list.statusLabel.isEmpty ? "Loading..." : list.statusLabel)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.treeMutedFg)
                    .padding(Spacing.lg)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        let extensionHints = list.surface == .extensionSidebar
                            ? Self.extensionRowVisualHints(rows: state.rows, list: list)
                            : []
                        LazyVStack(alignment: .leading, spacing: list.surface == .extensionSidebar ? Spacing.xs : Spacing.hairline) {
                            ForEach(Array(state.rows.refs.enumerated()), id: \.element.id) { pos, ref in
                                let row = state.rows[ref.index]
                                let hint = pos < extensionHints.count ? extensionHints[pos] : ExtensionRowVisualHint()
                                sidebarRow(row, list: list, visualHint: hint)
                                    .id(ref.id)
                            }
                        }
                        .padding(.vertical, Spacing.sm)
                        .modernOverlayScrollbars()
                    }
                    .onChange(of: state.focusedKeyboardTarget) { _, target in
                        guard let target, target.rowID != 0 else { return }
                        state.lastScrolledRowID = target.rowID
                        proxy.scrollTo(target.rowID)
                    }
                    .onChange(of: SidebarSelectionRevealKey(focused: list.focused, selectedID: list.selectedID)) { _, reveal in
                        guard reveal.focused, reveal.selectedID != 0 else { return }
                        state.lastScrolledRowID = reveal.selectedID
                        proxy.scrollTo(reveal.selectedID)
                    }
                    .onAppear {
                        if let target = state.focusedKeyboardTarget, target.rowID != 0 {
                            state.lastScrolledRowID = target.rowID
                            proxy.scrollTo(target.rowID)
                        } else if list.focused, list.selectedID != 0 {
                            state.lastScrolledRowID = list.selectedID
                            proxy.scrollTo(list.selectedID)
                        }
                    }
                }
            }

            if !list.footerCaption.isEmpty || !footerControls.isEmpty {
                if list.surface == .extensionSidebar {
                    Rectangle()
                        .fill(theme.treeSeparatorFg.opacity(0.22))
                        .frame(height: Spacing.pixel)
                }
                HStack(spacing: Spacing.sm) {
                    if !list.footerCaption.isEmpty {
                        Text(list.footerCaption)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.treeMutedFg)
                            .lineLimit(1)
                    }
                    if !list.footerCaption.isEmpty || list.surface != .extensionSidebar {
                        Spacer(minLength: Spacing.sm)
                    }
                    ForEach(Array(footerControls.enumerated()), id: \.offset) { _, control in
                        let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
                        let isSplitMenu = list.surface == .extensionSidebar && control.actionID == "open_split_menu"
                        let targetRowID: UInt64 = isSplitMenu ? list.selectedID : 0
                        Button {
                            emit(actionID: control.actionID, rowID: targetRowID, from: list)
                        } label: {
                            if isSplitMenu {
                                HStack(spacing: Spacing.xs) {
                                    Image(systemName: "rectangle.split.2x1")
                                        .font(Typography.font(.small))
                                    Text(control.label)
                                        .font(Typography.font(.body, weight: .medium))
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(Typography.font(.symbol, weight: .semibold))
                                        .foregroundStyle(isDisabled ? theme.roleColor(.textMuted).opacity(0.45) : theme.roleColor(.textMuted))
                                }
                                .foregroundStyle(isDisabled ? theme.roleColor(.textMuted).opacity(0.45) : theme.roleColor(.text))
                                .padding(.horizontal, Spacing.md)
                                .padding(.vertical, Spacing.xs)
                                .background(
                                    theme.roleColor(.text).opacity(isDisabled ? 0.03 : 0.06),
                                    in: RoundedRectangle(cornerRadius: Radius.md)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: Radius.md)
                                        .strokeBorder(
                                            isFocused(rowID: targetRowID, actionID: control.actionID)
                                                ? theme.roleColor(.focus)
                                                : theme.treeSeparatorFg.opacity(0.28),
                                            lineWidth: Spacing.pixel
                                        )
                                }
                                .contentShape(Rectangle())
                            } else {
                                Text(control.label)
                                    .font(Typography.font(.small, weight: .semibold))
                                    .foregroundStyle(isDisabled ? theme.treeMutedFg.opacity(0.45) : theme.accent)
                                    .padding(.horizontal, Spacing.xs)
                                    .padding(.vertical, Spacing.pixel)
                                    .overlay {
                                        if isFocused(rowID: targetRowID, actionID: control.actionID) {
                                            RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                                        }
                                    }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(isDisabled)
                        .accessibilityLabel(control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel)
                    }
                    if list.surface == .extensionSidebar && list.footerCaption.isEmpty {
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(list.surface == .extensionSidebar ? theme.treeBg : Color.clear)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.treeBg)
        .background(
            StructuredListKeyboardHost(
                state: state,
                kind: focusKind,
                focusPolicy: focusPolicy,
                sendAction: sendAction
            )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(list.title)
    }

    static func rowAccessibleLabel(_ row: Wire.StructuredListRow, isCurrent: Bool = false) -> String {
        var parts = [row.title, row.subtitle, row.badge, row.meta].filter { !$0.isEmpty }
        if isCurrent {
            parts.append("current")
        }
        return parts.joined(separator: ", ")
    }

    private func isFocused(rowID: UInt64, actionID: String) -> Bool {
        state.focusedKeyboardTarget?.rowID == rowID && state.focusedKeyboardTarget?.actionID == actionID
    }

    @ViewBuilder
    private func sidebarRowContent(
        _ row: Wire.StructuredListRow,
        list: Wire.StructuredList,
        isSection: Bool,
        isCurrent: Bool,
        iconName: String?,
        statusColor: Color
    ) -> some View {
        HStack(spacing: Spacing.xs) {
            if list.surface == .extensionSidebar && !isSection && (row.glyph != .none || !row.icon.isEmpty) {
                extensionLeadingMark(row: row, statusColor: statusColor)
            } else if let iconName {
                Image(systemName: iconName)
                    .font(Typography.font(.body))
                    .foregroundStyle(list.surface == .observatory ? observatoryGlyphColor(row.glyph) : statusColor)
                    .frame(width: 16)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: Spacing.hairline) {
                HStack(spacing: Spacing.xs) {
                    if list.surface == .observatory {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                    } else if isCurrent && (list.surface != .extensionSidebar || (row.glyph == .none && row.icon.isEmpty)) {
                        Circle()
                            .fill(theme.accent)
                            .frame(width: 6, height: 6)
                    }
                    Text(row.title)
                        .font(Typography.font(isSection ? .small : .emphasis, weight: (isSection || isCurrent) ? .semibold : .medium))
                        .lineLimit(list.surface == .extensionSidebar && !isSection ? 2 : 1)
                        .foregroundStyle(isSection ? theme.treeMutedFg : (isCurrent ? theme.accent : theme.treeFg))
                }
                if !row.subtitle.isEmpty {
                    Text(row.subtitle)
                        .font(Typography.font(.body).monospacedDigit())
                        .lineLimit(1)
                        .foregroundStyle(theme.treeMutedFg)
                }
                if list.surface == .extensionSidebar && row.flags.contains(.tinted) && !row.badge.isEmpty {
                    Text(row.badge)
                        .font(Typography.font(.small, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.text))
                        .padding(.horizontal, Spacing.md)
                        .padding(.vertical, Spacing.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.agentCodeBg, in: RoundedRectangle(cornerRadius: Radius.md))
                        .padding(.top, Spacing.xs)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !row.badge.isEmpty && !(list.surface == .extensionSidebar && row.flags.contains(.tinted)) {
                Text(row.badge)
                    .font(Typography.font(.body).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(theme.treeMutedFg)
                    .padding(.horizontal, Spacing.xs)
                    .padding(.vertical, Spacing.pixel)
                    .background(theme.treeSelectionBg.opacity(0.35), in: RoundedRectangle(cornerRadius: Radius.sm))
            }

            if !row.meta.isEmpty {
                Text(row.meta)
                    .font(Typography.font(.body).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(theme.treeMutedFg)
            }

            if !row.samples.isEmpty {
                SparklineView(data: row.samples, color: statusColor)
                    .frame(width: 32, height: 14)
            }
        }
        .contentShape(Rectangle())
    }

    private func extensionScopeTabs(_ filters: [Wire.StructuredListControl], list: Wire.StructuredList) -> some View {
        ScrollViewReader { filterProxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.xl) {
                    ForEach(Array(filters.enumerated()), id: \.offset) { _, control in
                        let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
                        let isActive = control.flags.contains(.active)
                        let filterID = "filter:\(control.actionID)"
                        Button {
                            emit(actionID: control.actionID, rowID: 0, from: list)
                        } label: {
                            HStack(spacing: Spacing.xs) {
                                Text(control.label)
                                    .font(Typography.font(.body, weight: isActive ? .medium : .regular))
                                    .foregroundStyle(isDisabled ? theme.roleColor(.textMuted).opacity(0.45) : (isActive ? theme.roleColor(.text) : theme.roleColor(.textMuted)))
                                if !control.value.isEmpty {
                                    Text(control.value)
                                        .font(Typography.font(.small).monospacedDigit())
                                        .foregroundStyle(extensionToneColor(control.tone))
                                }
                            }
                            .frame(maxHeight: .infinity)
                            .overlay(alignment: .bottom) {
                                if isActive {
                                    Rectangle()
                                        .fill(theme.roleColor(.text).opacity(0.65))
                                        .frame(height: 1.5)
                                }
                            }
                            .overlay {
                                if isFocused(rowID: 0, actionID: control.actionID) {
                                    RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.roleColor(.focus), lineWidth: 1)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .id(filterID)
                        .buttonStyle(.plain)
                        .disabled(isDisabled)
                        .accessibilityLabel(control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel)
                        .accessibilityValue(control.value)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Spacing.lg)
                .frame(minHeight: 28)
            }
            .onChange(of: state.focusedKeyboardTarget) { _, target in
                guard let target, target.rowID == 0, target.stableID.hasPrefix("filter:") else { return }
                state.lastScrolledControlID = target.stableID
                filterProxy.scrollTo(target.stableID, anchor: .center)
            }
            .onAppear {
                if let target = state.focusedKeyboardTarget, target.rowID == 0, target.stableID.hasPrefix("filter:") {
                    state.lastScrolledControlID = target.stableID
                    filterProxy.scrollTo(target.stableID, anchor: .center)
                }
            }
        }
        .frame(height: 28)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.treeSeparatorFg.opacity(0.22))
                .frame(height: Spacing.pixel)
                .allowsHitTesting(false)
        }
    }

    private func extensionToneColor(_ tone: Wire.StructuredListTone) -> Color {
        switch tone {
        case .warning: theme.roleColor(.needsYou)
        case .accent: theme.roleColor(.minga)
        case .error: theme.roleColor(.failure)
        case .success: theme.roleColor(.done)
        case .none, .info, .hint, .muted: theme.roleColor(.textMuted)
        }
    }

    private struct ExtensionRowVisualHint {
        var showTopHairline: Bool = false
        var isOlderBucket: Bool = false
    }

    private static func extensionRowVisualHints(rows: StructuredListState.Rows, list: Wire.StructuredList) -> [ExtensionRowVisualHint] {
        var hints: [ExtensionRowVisualHint] = []
        hints.reserveCapacity(rows.refs.count)
        var prevPlain = false
        var olderBucket = false
        for ref in rows.refs {
            let row = rows[ref.index]
            let isSection = row.flags.contains(.sectionHeader)
            if isSection {
                let lower = row.title.lowercased()
                if lower == "yesterday" || lower == "earlier" {
                    olderBucket = true
                } else if lower == "today" {
                    olderBucket = false
                }
                hints.append(ExtensionRowVisualHint(showTopHairline: false, isOlderBucket: olderBucket))
                prevPlain = false
            } else {
                let rawSelected = row.id == list.selectedID && list.selectedID != 0
                let isSelected = list.flags.contains(.selectionOnlyWhenFocused) ? (list.focused && rawSelected) : rawSelected
                let isCurrent = list.currentID != 0 && row.id == list.currentID
                let isTinted = row.flags.contains(.tinted)
                let isPlain = !isTinted && !isSelected && !isCurrent
                hints.append(ExtensionRowVisualHint(showTopHairline: isPlain && prevPlain, isOlderBucket: olderBucket))
                prevPlain = isPlain
            }
        }
        return hints
    }

    private func sidebarRow(_ row: Wire.StructuredListRow, list: Wire.StructuredList, visualHint: ExtensionRowVisualHint = ExtensionRowVisualHint()) -> some View {
        let rawSelected = row.id == list.selectedID && list.selectedID != 0
        let isSelected = list.flags.contains(.selectionOnlyWhenFocused) ? (list.focused && rawSelected) : rawSelected
        let isExpandable = row.flags.contains(.expandable)
        let isExpanded = row.flags.contains(.expanded)
        let isSection = row.flags.contains(.sectionHeader)
        let isCurrent = !isSection && list.currentID != 0 && row.id == list.currentID

        if list.surface == .extensionSidebar {
            return AnyView(
                extensionSidebarRow(
                    row,
                    list: list,
                    isSelected: isSelected,
                    isExpandable: isExpandable,
                    isExpanded: isExpanded,
                    isSection: isSection,
                    isCurrent: isCurrent,
                    visualHint: visualHint
                )
            )
        }

        let statusColor = toneColor(row.tone)
        let iconName = glyphSymbol(row.glyph) ?? (row.icon.isEmpty ? nil : row.icon)

        return AnyView(
            HStack(spacing: Spacing.sm) {
                if isExpandable {
                    Button {
                        emit(actionID: "toggle", rowID: row.id, from: list)
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(Typography.font(.caption, weight: .semibold))
                            .foregroundStyle(theme.treeMutedFg)
                            .frame(width: 14, height: 20)
                            .overlay {
                                if isFocused(rowID: row.id, actionID: "toggle") {
                                    RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse \(row.title)" : "Expand \(row.title)")
                } else if list.surface == .observatory {
                    Color.clear.frame(width: 14).allowsHitTesting(false)
                }

                if isSection {
                    sidebarRowContent(row, list: list, isSection: true, isCurrent: false, iconName: iconName, statusColor: statusColor)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(Self.rowAccessibleLabel(row))
                        .accessibilityAddTraits(.isHeader)
                } else {
                    Button {
                        emit(actionID: "visit", rowID: row.id, from: list)
                    } label: {
                        sidebarRowContent(row, list: list, isSection: false, isCurrent: isCurrent, iconName: iconName, statusColor: statusColor)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay {
                        if isFocused(rowID: row.id, actionID: "visit") {
                            RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                        }
                    }
                    .accessibilityLabel(Self.rowAccessibleLabel(row, isCurrent: isCurrent))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }

                ForEach(Array(row.actions.enumerated()), id: \.offset) { _, control in
                    if control.kind == .rowAction {
                        let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
                        let actionLabel = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                        Button {
                            emit(actionID: control.actionID, rowID: row.id, from: list)
                        } label: {
                            sidebarRowActionLabel(control)
                                .foregroundStyle(isDisabled ? theme.treeMutedFg.opacity(0.45) : theme.treeMutedFg)
                                .frame(minWidth: 20, minHeight: 24)
                                .overlay {
                                    if isFocused(rowID: row.id, actionID: control.actionID) {
                                        RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isDisabled)
                        .accessibilityLabel(actionLabel)
                    }
                }
            }
            .padding(.leading, CGFloat(row.depth) * Spacing.lg + Spacing.lg)
            .padding(.trailing, Spacing.lg)
            .padding(.vertical, Spacing.sm)
            .background(sidebarRowBackground(row, isSelected: isSelected, statusColor: statusColor), in: RoundedRectangle(cornerRadius: Radius.sm))
            .overlay(alignment: .leading) {
                if isCurrent && list.surface != .observatory {
                    RoundedRectangle(cornerRadius: Radius.accent)
                        .fill(theme.accent)
                        .frame(width: 2)
                        .padding(.vertical, Spacing.xs)
                }
            }
            .overlay {
                if !isSection {
                    SecondaryClick {
                        guard list.offer != 0 else { return }
                        emit(actionID: "act_menu", rowID: row.id, from: list)
                    }
                    .accessibilityHidden(true)
                }
            }
        )
    }

    @ViewBuilder
    private func extensionSidebarRow(
        _ row: Wire.StructuredListRow,
        list: Wire.StructuredList,
        isSelected: Bool,
        isExpandable: Bool,
        isExpanded: Bool,
        isSection: Bool,
        isCurrent: Bool,
        visualHint: ExtensionRowVisualHint
    ) -> some View {
        let statusColor = extensionToneColor(row.tone)
        let isTinted = row.flags.contains(.tinted)
        let rowActions = row.actions.filter { $0.kind == .rowAction }
        let hoverControls = row.actions.filter { $0.kind == .toolbar }
        let isTimeBucket = ["today", "yesterday", "earlier"].contains(row.title.lowercased())

        if isSection && isExpandable && isTimeBucket {
            Button {
                emit(actionID: "toggle", rowID: row.id, from: list)
            } label: {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(Typography.font(.caption, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.textMuted))
                    Text(row.title)
                        .textCase(.uppercase)
                        .font(Typography.font(.small, weight: .medium))
                        .tracking(0.7)
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                    Rectangle()
                        .fill(theme.treeSeparatorFg.opacity(0.22))
                        .frame(height: Spacing.pixel)
                    if !row.badge.isEmpty {
                        Text(row.badge)
                            .font(Typography.font(.small, weight: .medium).monospacedDigit())
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if !row.meta.isEmpty {
                        Text(row.meta)
                            .font(Typography.font(.small).monospacedDigit())
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .frame(height: 24)
                .padding(.horizontal, Spacing.lg)
                .padding(.top, Spacing.sm)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay {
                if isFocused(rowID: row.id, actionID: "toggle") {
                    RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.roleColor(.focus), lineWidth: 1)
                }
            }
            .accessibilityLabel(isExpanded ? "Collapse \(row.title)" : "Expand \(row.title)")
            .accessibilityAddTraits(.isHeader)
        } else if isSection && isExpandable {
            Button {
                emit(actionID: "toggle", rowID: row.id, from: list)
            } label: {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(Typography.font(.caption, weight: .semibold))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .frame(width: 12)
                    Text(row.title)
                        .font(Typography.font(.body, weight: .medium))
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .lineLimit(1)
                    if !row.subtitle.isEmpty {
                        Text(row.subtitle)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .lineLimit(1)
                    }
                    Rectangle()
                        .fill(theme.treeSeparatorFg.opacity(0.22))
                        .frame(height: Spacing.pixel)
                    if !row.badge.isEmpty {
                        Text(row.badge)
                            .font(Typography.font(.small, weight: .medium).monospacedDigit())
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if !row.meta.isEmpty {
                        Text(row.meta)
                            .font(Typography.font(.small).monospacedDigit())
                            .foregroundStyle(theme.roleColor(.textMuted))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .frame(height: 28)
                .padding(.horizontal, Spacing.lg)
                .padding(.top, Spacing.sm)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay {
                if isFocused(rowID: row.id, actionID: "toggle") {
                    RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.roleColor(.focus), lineWidth: 1)
                }
            }
            .accessibilityLabel(isExpanded ? "Collapse \(row.title)" : "Expand \(row.title)")
            .accessibilityAddTraits(.isHeader)
        } else if isSection {
            HStack(spacing: Spacing.md) {
                Text(row.title)
                    .textCase(.uppercase)
                    .font(Typography.font(.small, weight: .medium))
                    .tracking(0.7)
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                Rectangle()
                    .fill(theme.treeSeparatorFg.opacity(0.22))
                    .frame(height: Spacing.pixel)
                if !row.badge.isEmpty {
                    Text(row.badge)
                        .font(Typography.font(.small, weight: .medium).monospacedDigit())
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .fixedSize(horizontal: true, vertical: false)
                }
                if !row.meta.isEmpty {
                    Text(row.meta)
                        .font(Typography.font(.small).monospacedDigit())
                        .foregroundStyle(theme.roleColor(.textMuted))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(height: 24)
            .padding(.horizontal, Spacing.lg)
            .padding(.top, Spacing.sm)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Self.rowAccessibleLabel(row))
            .accessibilityAddTraits(.isHeader)
        } else {
            let isHovered = hoveredRowID == row.id
            let cardFill: Color = {
                if isTinted {
                    return statusColor.opacity(isSelected ? 0.13 : 0.065)
                }
                if isSelected {
                    return theme.treeSelectionBg.opacity(0.55)
                }
                if isCurrent {
                    return theme.treeSelectionBg.opacity(0.42)
                }
                if isHovered {
                    return theme.treeSelectionBg.opacity(0.28)
                }
                return Color.clear
            }()
            let cardBorder: Color = {
                if isSelected {
                    return theme.roleColor(.focus).opacity(0.72)
                }
                return Color.clear
            }()
            let edgeColor: Color? = {
                if row.flags.contains(.edgeMark) {
                    return statusColor
                }
                if isCurrent {
                    return theme.roleColor(.focus)
                }
                return nil
            }()

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: Spacing.sm) {
                    Button {
                        emit(actionID: "visit", rowID: row.id, from: list)
                    } label: {
                        extensionLeadingMark(row: row, statusColor: statusColor)
                            .frame(width: 18, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: Spacing.hairline) {
                        Button {
                            emit(actionID: "visit", rowID: row.id, from: list)
                        } label: {
                            Text(row.title)
                                .font(Typography.font(.body, weight: .regular))
                                .lineSpacing(2)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(
                                    (isSelected || isCurrent || isTinted)
                                        ? theme.roleColor(.text)
                                        : theme.roleColor(.text).opacity(visualHint.isOlderBucket ? 0.72 : 0.88)
                                )
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Self.rowAccessibleLabel(row, isCurrent: isCurrent))
                        .accessibilityAddTraits(isSelected ? .isSelected : [])

                        if !row.subtitle.isEmpty || !row.meta.isEmpty || (!isTinted && !row.badge.isEmpty) || isExpandable {
                            HStack(spacing: Spacing.xs) {
                                Button {
                                    emit(actionID: "visit", rowID: row.id, from: list)
                                } label: {
                                    HStack(spacing: 0) {
                                        extensionRowSubtitle(row.subtitle, glyph: row.glyph, statusColor: statusColor)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: Spacing.xs)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityHidden(true)

                                if isExpandable {
                                    Button {
                                        emit(actionID: "toggle", rowID: row.id, from: list)
                                    } label: {
                                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                            .font(Typography.font(.caption, weight: .semibold))
                                            .foregroundStyle(statusColor)
                                            .padding(.horizontal, Spacing.hairline)
                                            .overlay {
                                                if isFocused(rowID: row.id, actionID: "toggle") {
                                                    RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.roleColor(.focus), lineWidth: 1)
                                                }
                                            }
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(isExpanded ? "Collapse \(row.title)" : "Expand \(row.title)")
                                }

                                if (!isTinted && !row.badge.isEmpty) || !row.meta.isEmpty {
                                    Button {
                                        emit(actionID: "visit", rowID: row.id, from: list)
                                    } label: {
                                        HStack(spacing: Spacing.xs) {
                                            if !isTinted && !row.badge.isEmpty {
                                                Text(row.badge)
                                                    .font(Typography.font(.small).monospacedDigit())
                                                    .foregroundStyle(statusColor)
                                                    .fixedSize(horizontal: true, vertical: false)
                                            }
                                            if !row.meta.isEmpty {
                                                Text(row.meta)
                                                    .font(Typography.font(.small).monospacedDigit())
                                                    .foregroundStyle(theme.roleColor(.textMuted))
                                                    .fixedSize(horizontal: true, vertical: false)
                                            }
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityHidden(true)
                                }
                            }
                        }

                        if isTinted && !row.badge.isEmpty {
                            Button {
                                emit(actionID: "visit", rowID: row.id, from: list)
                            } label: {
                                Text(row.badge)
                                    .font(Typography.font(.small, design: .monospaced))
                                    .foregroundStyle(theme.roleColor(.text))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, Spacing.md)
                                    .padding(.vertical, Spacing.sm)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(theme.agentCodeBg, in: RoundedRectangle(cornerRadius: Radius.md))
                                    .padding(.top, Spacing.xs)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .overlay {
                    if isFocused(rowID: row.id, actionID: "visit") {
                        RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.roleColor(.focus), lineWidth: 1)
                    }
                }

                if !rowActions.isEmpty {
                    let leadingActions = rowActions.filter { $0.tone != .error }
                    let trailingActions = rowActions.filter { $0.tone == .error }
                    ExtensionApprovalActionsLayout(
                        horizontalSpacing: Spacing.sm,
                        verticalSpacing: Spacing.xs,
                        leadingCount: leadingActions.count
                    ) {
                        ForEach(Array(leadingActions.enumerated()), id: \.offset) { _, control in
                            extensionApprovalButton(control, row: row, list: list)
                        }
                        ForEach(Array(trailingActions.enumerated()), id: \.offset) { _, control in
                            extensionApprovalButton(control, row: row, list: list)
                        }
                    }
                    .padding(.leading, Self.extensionMarkSlotWidth + Spacing.sm)
                    .padding(.top, Spacing.md)
                }
            }
            .padding(.leading, CGFloat(row.depth) * Spacing.lg + Spacing.md)
            .padding(.trailing, Spacing.md)
            .padding(.vertical, Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(cardFill)
            .overlay(alignment: .leading) {
                if let edgeColor {
                    Rectangle()
                        .fill(edgeColor)
                        .frame(width: row.flags.contains(.edgeMark) ? 2.5 : 2)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Radius.md))
            .overlay {
                if cardBorder != .clear {
                    RoundedRectangle(cornerRadius: Radius.md)
                        .strokeBorder(cardBorder, lineWidth: Spacing.pixel)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                if visualHint.showTopHairline {
                    Rectangle()
                        .fill(theme.treeSeparatorFg.opacity(0.14))
                        .frame(height: Spacing.pixel)
                        .padding(.leading, CGFloat(row.depth) * Spacing.lg + Spacing.md + Self.extensionMarkSlotWidth + Spacing.sm)
                        .padding(.trailing, Spacing.md)
                        .offset(y: -(Spacing.xs / 2))
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                SecondaryClick {
                    guard list.offer != 0 else { return }
                    emit(actionID: "act_menu", rowID: row.id, from: list)
                }
                .accessibilityHidden(true)
            }
            .overlay(alignment: .topTrailing) {
                if isHovered && !hoverControls.isEmpty {
                    HStack(spacing: Spacing.hairline) {
                        ForEach(Array(hoverControls.enumerated()), id: \.offset) { _, control in
                            let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
                            let baseLabel = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                            let tooltip = control.key.isEmpty ? baseLabel : "\(baseLabel) (\(control.key))"
                            ExtensionRowHoverButton(
                                systemName: Self.extensionHoverSymbol(for: control.actionID),
                                fg: theme.roleColor(.textMuted),
                                tooltip: tooltip,
                                accessibilityLabel: baseLabel,
                                isDisabled: isDisabled
                            ) {
                                emit(actionID: control.actionID, rowID: row.id, from: list)
                            }
                        }
                    }
                    .padding(.leading, Spacing.lg)
                    .padding(.trailing, Spacing.hairline)
                    .background {
                        ZStack {
                            theme.treeBg
                            cardFill
                        }
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0),
                                    .init(color: theme.treeBg, location: 0.28),
                                    .init(color: theme.treeBg, location: 1)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
                    .padding(.top, Spacing.xs)
                    .padding(.trailing, Spacing.xs)
                }
            }
            .background {
                ExtensionRowHoverTracker { hovering in
                    if hovering {
                        hoveredRowID = row.id
                    } else if hoveredRowID == row.id {
                        hoveredRowID = nil
                    }
                }
                .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .accessibilityActions {
                ForEach(Array(hoverControls.enumerated()), id: \.offset) { _, control in
                    if sendAction != nil && list.offer != 0 && !control.flags.contains(.disabled) {
                        let baseLabel = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                        Button(baseLabel) {
                            emit(actionID: control.actionID, rowID: row.id, from: list)
                        }
                    }
                }
            }
            .padding(.horizontal, Spacing.xs)
        }
    }

    static func extensionHoverSymbol(for actionID: String) -> String {
        switch actionID {
        case "archive": "archivebox"
        case "restore": "arrow.uturn.backward"
        case "act_menu": "ellipsis"
        default: "ellipsis"
        }
    }

    @ViewBuilder
    private func extensionRowSubtitle(_ subtitle: String, glyph: Wire.StructuredListGlyph, statusColor: Color) -> some View {
        if subtitle.isEmpty {
            EmptyView()
        } else if let range = subtitle.range(of: " · "), (glyph == .waiting || glyph == .failed || glyph == .error) {
            let prefix = String(subtitle[..<range.lowerBound])
            let rest = String(subtitle[range.upperBound...])
            HStack(spacing: Spacing.xs) {
                Text(prefix)
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(statusColor)
                    .fixedSize(horizontal: true, vertical: false)
                Text("·")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.roleColor(.textMuted))
                Text(rest)
                    .font(Typography.font(.small, design: glyph == .waiting ? .monospaced : .default))
                    .foregroundStyle(glyph == .waiting ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else if glyph == .waiting || glyph == .failed || glyph == .error {
            Text(subtitle)
                .font(Typography.font(.small, weight: .medium))
                .foregroundStyle(statusColor)
        } else if glyph == .working {
            Text(subtitle)
                .font(Typography.font(.small))
                .foregroundStyle(statusColor)
        } else {
            let parts = subtitle.components(separatedBy: " · ")
            HStack(spacing: Spacing.xs) {
                ForEach(Array(parts.enumerated()), id: \.offset) { idx, part in
                    if idx > 0 {
                        Text("·")
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.roleColor(.textMuted))
                    }
                    extensionMetadataSegment(part)
                }
            }
        }
    }

    @ViewBuilder
    private func extensionMetadataSegment(_ part: String) -> some View {
        if let diff = Self.parseDiffStatSegment(part) {
            HStack(spacing: Spacing.xs) {
                if let added = diff.added {
                    Text(added)
                        .font(Typography.font(.small, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.done))
                        .fixedSize(horizontal: true, vertical: false)
                }
                if let removed = diff.removed {
                    Text(removed)
                        .font(Typography.font(.small, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.failure))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        } else if part.hasPrefix("on ") {
            Text(part)
                .font(Typography.font(.small))
                .foregroundStyle(theme.gutterInfoFg)
        } else {
            Text(part)
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))
        }
    }

    private static func parseDiffStatSegment(_ part: String) -> (added: String?, removed: String?)? {
        let tokens = part.split(separator: " ").map(String.init)
        guard !tokens.isEmpty, tokens.count <= 2 else { return nil }
        var added: String?
        var removed: String?
        for token in tokens {
            if token.hasPrefix("+"), token.count > 1, token.dropFirst().allSatisfy(\.isNumber) {
                added = token
            } else if (token.hasPrefix("−") || token.hasPrefix("-")), token.count > 1, token.dropFirst().allSatisfy(\.isNumber) {
                removed = token
            } else {
                return nil
            }
        }
        return (added != nil || removed != nil) ? (added, removed) : nil
    }

    @ViewBuilder
    private func extensionApprovalButton(_ control: Wire.StructuredListControl, row: Wire.StructuredListRow, list: Wire.StructuredList) -> some View {
        let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
        let actionLabel = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
        let fg: Color = {
            switch control.tone {
            case .success: theme.roleColor(.done)
            case .error: theme.roleColor(.failure)
            default: theme.roleColor(.text)
            }
        }()
        let bg: Color = {
            switch control.tone {
            case .success: theme.roleColor(.done).opacity(0.16)
            case .error: theme.roleColor(.failure).opacity(0.08)
            default: theme.roleColor(.text).opacity(0.06)
            }
        }()
        let stroke: Color = {
            switch control.tone {
            case .success: theme.roleColor(.done).opacity(0.36)
            case .error: theme.roleColor(.failure).opacity(0.28)
            default: theme.treeSeparatorFg.opacity(0.28)
            }
        }()
        Button {
            emit(actionID: control.actionID, rowID: row.id, from: list)
        } label: {
            HStack(spacing: Spacing.xs) {
                Text(control.label)
                    .font(Typography.font(.body, weight: .medium))
                    .foregroundStyle(isDisabled ? fg.opacity(0.45) : fg)
                    .lineLimit(1)
                if !control.key.isEmpty {
                    Text(control.key)
                        .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                        .foregroundStyle(control.tone == .none ? theme.roleColor(.textMuted) : fg.opacity(0.85))
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, Spacing.md)
            .frame(height: 24)
            .background(bg, in: RoundedRectangle(cornerRadius: Radius.md))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.md)
                    .strokeBorder(
                        isFocused(rowID: row.id, actionID: control.actionID) ? theme.roleColor(.focus) : stroke,
                        lineWidth: Spacing.pixel
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(actionLabel)
    }

    private func sidebarRowBackground(_ row: Wire.StructuredListRow, isSelected: Bool, statusColor: Color) -> Color {
        if row.flags.contains(.tinted) && row.tone == .warning {
            return theme.roleColor(.needsYou).opacity(isSelected ? 0.13 : 0.065)
        }
        if isSelected {
            return theme.treeSelectionBg.opacity(0.55)
        }
        if row.flags.contains(.tinted) {
            return statusColor.opacity(0.065)
        }
        return Color.clear
    }

    @ViewBuilder
    private func extensionLeadingMark(row: Wire.StructuredListRow, statusColor: Color) -> some View {
        Group {
            switch row.glyph {
            case .waiting:
                if row.tone == .warning {
                    let markColor = theme.roleColor(.needsYou)
                    ZStack {
                        Circle()
                            .fill(markColor.opacity(0.25))
                            .frame(width: 9, height: 9)
                        Circle()
                            .fill(markColor)
                            .frame(width: 5, height: 5)
                    }
                } else {
                    Circle()
                        .stroke(theme.roleColor(.waiting), lineWidth: 1.3)
                        .frame(width: 5.5, height: 5.5)
                }
            case .working:
                ExtensionWorkingOrbitMark(color: theme.roleColor(.minga))
            case .failed, .error:
                StateMark(state: .failed, color: theme.roleColor(.failure))
                    .frame(width: 11, height: 11)
            case .done:
                Circle()
                    .fill(theme.roleColor(.done))
                    .frame(width: 5, height: 5)
            case .agentSession:
                if row.icon == "server.rack" {
                    Image(systemName: "server.rack")
                        .font(Typography.font(.caption))
                        .foregroundStyle(theme.gutterInfoFg)
                } else if !row.icon.isEmpty {
                    Image(systemName: row.icon)
                        .font(Typography.font(.small))
                        .foregroundStyle(statusColor)
                } else {
                    Circle()
                        .fill(theme.roleColor(.textMuted))
                        .frame(width: 4, height: 4)
                }
            default:
                if row.icon == "server.rack" {
                    Image(systemName: "server.rack")
                        .font(Typography.font(.caption))
                        .foregroundStyle(theme.gutterInfoFg)
                } else if !row.icon.isEmpty {
                    Image(systemName: row.icon)
                        .font(Typography.font(.small))
                        .foregroundStyle(statusColor)
                } else {
                    Circle()
                        .fill(theme.roleColor(.textMuted))
                        .frame(width: 4, height: 4)
                }
            }
        }
        .frame(width: 16)
        .accessibilityHidden(true)
    }

    private struct ExtensionWorkingOrbitMark: View {
        let color: Color
        @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
        @Environment(\.motionPaused) private var motionPaused

        private var reduceMotion: Bool { systemReduceMotion || motionPaused }

        var body: some View {
            TimelineView(.animation(paused: reduceMotion)) { context in
                ZStack {
                    Circle()
                        .stroke(color.opacity(0.28), lineWidth: 1.35)
                        .frame(width: 8.25, height: 8.25)
                    Circle()
                        .trim(from: 0.75, to: 1.0)
                        .stroke(color, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                        .frame(width: 8.25, height: 8.25)
                    Circle()
                        .fill(color)
                        .frame(width: 2.5, height: 2.5)
                        .offset(x: 4.125, y: 0)
                }
                .rotationEffect(.degrees(reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360))
            }
            .frame(width: 11, height: 11)
        }
    }

    @ViewBuilder
    private func sidebarRowActionLabel(_ control: Wire.StructuredListControl) -> some View {
        let label = control.label
        if label.isEmpty {
            Image(systemName: "info.circle")
                .font(Typography.font(.body))
        } else if NSImage(systemSymbolName: label, accessibilityDescription: nil) != nil {
            Image(systemName: label)
                .font(Typography.font(.body))
        } else {
            HStack(spacing: Spacing.xs) {
                Text(label)
                    .font(Typography.font(.small, weight: .medium))
                if !control.key.isEmpty {
                    Text(control.key)
                        .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.roleColor(.textMuted))
                }
            }
            .padding(.horizontal, Spacing.xs)
        }
    }

    private func queryFilterBar(_ queryControl: Wire.StructuredListControl, list: Wire.StructuredList) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "magnifyingglass")
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))
            if list.surface == .snapshotDrawer {
                let filterOffer = state.filterOffer
                StructuredListFilterField(
                    text: draftFilterOffer == filterOffer ? queryDraft : queryControl.value,
                    label: queryControl.accessibilityLabel,
                    placeholder: queryControl.label.isEmpty ? "Filter..." : queryControl.label,
                    textColor: theme.roleColor(.text),
                    placeholderColor: theme.roleColor(.textMuted),
                    offer: filterOffer ?? 0,
                    drawerFocused: filterOffer != nil,
                    wantsFocus: filterOffer != nil && queryControl.flags.contains(.active),
                    queryDidChange: { query in
                        guard let filterOffer, state.filterOffer == filterOffer else { return }
                        draftFilterOffer = filterOffer
                        pendingQueryDraft = query
                        queryDraft = query
                        emitPayload(actionID: "set_query", rowID: 0, payload: query, from: list, offer: filterOffer)
                    },
                    sendAction: { actionID in
                        guard let filterOffer, state.filterOffer == filterOffer else { return }
                        if actionID == "select_next" || actionID == "select_prev" {
                            emit(actionID: actionID, rowID: 0, from: state.list)
                        } else {
                            finishQuery(actionID, from: list, filterOffer: filterOffer)
                        }
                    }
                )
                // A new authority gets a new AppKit field editor and delegate.
                // Callbacks already queued by the preceding editor keep its token.
                .id(filterOffer)
                .accessibilityLabel(queryControl.accessibilityLabel)
                .disabled(filterOffer == nil || queryControl.flags.contains(.disabled))
            } else {
                TextField(
                    "",
                    text: $queryDraft,
                    prompt: Text(queryControl.label.isEmpty ? "Filter..." : queryControl.label)
                        .foregroundStyle(theme.roleColor(.textMuted))
                )
                .textFieldStyle(.plain)
                .font(Typography.font(.body))
                .foregroundStyle(theme.roleColor(.text))
                .accessibilityLabel(queryControl.accessibilityLabel)
                .disabled(queryControl.flags.contains(.disabled))
                .onChange(of: queryDraft) { _, next in
                    handleQueryDraftChange(next, list: list)
                }
                .onSubmit {
                    emit(actionID: "finish_filter", rowID: 0, from: list)
                }
                .onKeyPress { press in
                    let mods = press.modifiers
                    if mods.isEmpty {
                        if press.key == .downArrow {
                            emit(actionID: "select_next", rowID: 0, from: list)
                            return .handled
                        }
                        if press.key == .upArrow {
                            emit(actionID: "select_prev", rowID: 0, from: list)
                            return .handled
                        }
                    } else if mods == .control {
                        if press.key == KeyEquivalent("j") || press.key == KeyEquivalent("n") ||
                            press.characters == "j" || press.characters == "n" {
                            emit(actionID: "select_next", rowID: 0, from: list)
                            return .handled
                        }
                        if press.key == KeyEquivalent("k") || press.key == KeyEquivalent("p") ||
                            press.characters == "k" || press.characters == "p" {
                            emit(actionID: "select_prev", rowID: 0, from: list)
                            return .handled
                        }
                    }
                    return .ignored
                }
                .onExitCommand {
                    pendingQueryDraft = nil
                    lastSentQueryOffer = 0
                    setQueryDraftSilently("")
                    emit(actionID: "clear_filter", rowID: 0, from: list)
                }
            }
            if !(list.surface == .snapshotDrawer && draftFilterOffer != state.filterOffer ? queryControl.value : queryDraft).isEmpty {
                let filterOffer = state.filterOffer
                Button {
                    finishQuery("clear_filter", from: list, filterOffer: filterOffer)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                }
                .id(filterOffer)
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
                .disabled(list.surface == .snapshotDrawer && filterOffer == nil)
            }
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
        .background(theme.agentCodeBg, in: RoundedRectangle(cornerRadius: Radius.md))
        .overlay {
            if (list.focused && queryControl.flags.contains(.active)) || isFocused(rowID: 0, actionID: "set_query") {
                RoundedRectangle(cornerRadius: Radius.md).stroke(theme.roleColor(.focus), lineWidth: 1)
            }
        }
        .onAppear {
            setQueryDraftSilently(pendingQueryDraft ?? queryControl.value)
        }
        .onDisappear {
            pendingQueryDraft = nil
            lastSentQueryOffer = 0
            draftFilterOffer = nil
            lastAppliedExternalQuery = nil
            queryDraft = ""
        }
        .onChange(of: list.offer) { _, nextOffer in
            if list.surface != .snapshotDrawer {
                reconcileQueryDraft(control: queryControl, offer: nextOffer, list: list)
            }
        }
        .onChange(of: state.filterOffer, initial: true) { _, next in
            guard list.surface == .snapshotDrawer, draftFilterOffer != next else { return }
            draftFilterOffer = next
            pendingQueryDraft = nil
            setQueryDraftSilently(queryControl.value)
        }
        .onChange(of: queryControl) { _, _ in
            reconcileQueryDraft(control: queryControl, offer: list.offer, list: list)
        }
        .onChange(of: state.clearPendingQueryCount) { _, _ in
            pendingQueryDraft = nil
            lastSentQueryOffer = 0
            setQueryDraftSilently("")
        }
    }

    private func setQueryDraftSilently(_ value: String) {
        guard queryDraft != value else { return }
        lastAppliedExternalQuery = value
        queryDraft = value
    }

    private func handleQueryDraftChange(_ next: String, list: Wire.StructuredList) {
        if let applied = lastAppliedExternalQuery, applied == next {
            lastAppliedExternalQuery = nil
            return
        }
        lastAppliedExternalQuery = nil
        pendingQueryDraft = next
        lastSentQueryOffer = list.offer
        emitPayload(actionID: "set_query", rowID: 0, payload: next, from: list)
    }

    private func reconcileQueryDraft(control: Wire.StructuredListControl?, offer: UInt64, list: Wire.StructuredList) {
        guard let control else {
            pendingQueryDraft = nil
            lastSentQueryOffer = 0
            setQueryDraftSilently("")
            return
        }
        if list.surface == .snapshotDrawer, draftFilterOffer != state.filterOffer {
            draftFilterOffer = state.filterOffer
            pendingQueryDraft = nil
        }
        if let pending = pendingQueryDraft {
            if control.value == pending {
                pendingQueryDraft = nil
                lastSentQueryOffer = 0
            } else if list.surface != .snapshotDrawer && offer != 0 && offer != lastSentQueryOffer {
                lastSentQueryOffer = offer
                emitPayload(actionID: "set_query", rowID: 0, payload: pending, from: list)
            }
        } else {
            setQueryDraftSilently(control.value)
        }
    }

    private func finishQuery(_ actionID: String, from list: Wire.StructuredList, filterOffer: UInt64?) {
        let offer: UInt64
        if list.surface == .snapshotDrawer {
            guard let filterOffer, state.filterOffer == filterOffer else { return }
            offer = filterOffer
        } else {
            offer = list.offer
        }
        guard offer != 0 else { return }
        if actionID == "clear_filter" {
            pendingQueryDraft = nil
            lastSentQueryOffer = 0
            setQueryDraftSilently("")
        }
        sendAction?(.trigger(surface: list.surface, offer: offer, actionID: actionID, rowID: 0))
    }

    private func emitPayload(actionID: String, rowID: UInt64, payload: String, from list: Wire.StructuredList, offer: UInt64? = nil) {
        let admittedOffer = offer ?? list.offer
        guard admittedOffer != 0 else { return }
        sendAction?(.triggerPayload(surface: list.surface, offer: admittedOffer, actionID: actionID, rowID: rowID, auxID: 0, payload: payload))
    }

    private func observatoryGlyphColor(_ glyph: Wire.StructuredListGlyph) -> Color {
        switch glyph {
        case .supervisor: theme.treeDirFg
        case .buffer: theme.gutterInfoFg
        case .agentSession: theme.accent
        case .lsp: theme.gitModifiedFg
        case .service: theme.treeSecondaryFg
        default: theme.treeMutedFg
        }
    }

    // MARK: - Strip placement (`edit_timeline`)

    private func stripBody(_ list: Wire.StructuredList) -> some View {
        let stripHeight: CGFloat = 24
        let fileControlWidth: CGFloat = 320
        let summaryWidth: CGFloat = 100
        let toolbar = list.controls.filter { $0.kind == .toolbar }

        return HStack(spacing: 0) {
            ForEach(Array(toolbar.enumerated()), id: \.offset) { _, control in
                let isDisabled = sendAction == nil || list.offer == 0 || control.flags.contains(.disabled)
                let label = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                Button(control.label) {
                    emit(actionID: control.actionID, rowID: 0, from: list)
                }
                .buttonStyle(.plain)
                .font(Typography.font(.small, weight: .semibold))
                .foregroundStyle(isDisabled ? theme.editorFg.opacity(0.35) : theme.accent)
                .accessibilityLabel(label)
                .padding(.horizontal, Spacing.md)
                .overlay {
                    if isFocused(rowID: 0, actionID: control.actionID) {
                        RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                    }
                }
                .disabled(isDisabled)
                .help(label)
            }

            if !state.rows.isEmpty && list.status != .empty {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Spacing.md) {
                            ForEach(state.rows.refs) { ref in
                                let row = state.rows[ref.index]
                                let isCurrent = list.currentID != 0 && row.id == list.currentID
                                let dotColor: Color = isCurrent ? theme.accent : theme.editorFg.opacity(0.35)
                                Button {
                                    emit(actionID: "review_file", rowID: row.id, from: list)
                                } label: {
                                    HStack(spacing: Spacing.sm) {
                                        Circle()
                                            .fill(dotColor)
                                            .frame(width: 6, height: 6)
                                        if !row.subtitle.isEmpty {
                                            Text(row.subtitle)
                                                .font(Typography.font(.small, weight: .semibold))
                                                .foregroundStyle(theme.accent)
                                                .fixedSize()
                                        }
                                        Text(row.title)
                                            .font(Typography.font(.small, weight: .medium))
                                            .foregroundStyle(theme.editorFg)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        if !row.meta.isEmpty {
                                            Text(row.meta)
                                                .font(Typography.font(.caption, design: .monospaced))
                                                .foregroundStyle(theme.editorFg.opacity(0.65))
                                                .lineLimit(1)
                                                .frame(width: summaryWidth, alignment: .trailing)
                                        }
                                    }
                                    .padding(.horizontal, Spacing.md)
                                    .padding(.vertical, Spacing.xs)
                                    .containerRelativeFrame(.horizontal) { length, _ in
                                        min(fileControlWidth, max(0, length - 2 * Spacing.md))
                                    }
                                    .frame(height: stripHeight)
                                    .background(theme.editorFg.opacity(0.08))
                                    .clipShape(.rect(cornerRadius: Radius.sm))
                                    .contentShape(Rectangle())
                                }
                                .id(row.id)
                                .buttonStyle(.plain)
                                .disabled(sendAction == nil || list.offer == 0)
                                .overlay {
                                    if isFocused(rowID: row.id, actionID: "review_file") {
                                        RoundedRectangle(cornerRadius: Radius.sm).stroke(theme.accent, lineWidth: 1)
                                    }
                                }
                                .accessibilityLabel("Review \(row.title)")
                                .accessibilityValue(row.meta)
                                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                                .help("Review cumulative changes in \(row.title)")
                            }
                        }
                        .padding(.horizontal, Spacing.md)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: stripHeight)
                    .background(theme.editorBg.opacity(0.95))
                    .onChange(of: state.focusedKeyboardTarget) { _, target in
                        guard let target, target.rowID != 0 else { return }
                        state.lastScrolledRowID = target.rowID
                        proxy.scrollTo(target.rowID)
                    }
                    .onAppear {
                        if let target = state.focusedKeyboardTarget, target.rowID != 0 {
                            state.lastScrolledRowID = target.rowID
                            proxy.scrollTo(target.rowID)
                        }
                    }
                }
            } else {
                Text(list.subtitle.isEmpty ? "No changed files" : list.subtitle)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.editorFg.opacity(0.65))
                    .padding(.horizontal, Spacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: stripHeight)
                    .background(theme.editorBg.opacity(0.95))
            }
        }
        .background(
            StructuredListKeyboardHost(
                state: state,
                kind: .editTimeline,
                focusPolicy: focusPolicy,
                sendAction: sendAction
            )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(list.title)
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
        let filters = list.controls.filter { $0.kind == .filter && $0.actionID != "set_query" }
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
            if !filters.isEmpty {
                HStack(spacing: Spacing.xs) {
                    ForEach(Array(filters.enumerated()), id: \.offset) { _, control in
                        controlPill(control, list: list, compact: compact)
                    }
                }
            }
            Spacer(minLength: 0)
            if !toolbar.isEmpty {
                HStack(spacing: Spacing.lg) {
                    ForEach(Array(toolbar.enumerated()), id: \.offset) { _, control in
                        let hintToolbar = list.surface == .installOutput || list.surface == .snapshotDrawer
                        if !control.key.isEmpty && (controlSymbol(control) == nil || hintToolbar) {
                            toolbarHintControl(control, list: list, compact: compact)
                        } else {
                            controlPill(control, list: list, compact: compact)
                        }
                    }
                }
            }
            if list.surface == .installOutput || list.surface == .snapshotDrawer {
                ForEach(list.hints, id: \.key) { hint in
                    HStack(spacing: Spacing.xs) {
                        Text(hint.key).font(Typography.monospacedSmall)
                        if !compact {
                            Text(hint.label).font(Typography.font(.body))
                                .foregroundStyle(theme.roleColor(.textMuted))
                        }
                    }
                    .fixedSize()
                }
            }
        }
    }

    private func toolbarHintControl(_ control: Wire.StructuredListControl, list: Wire.StructuredList, compact: Bool) -> some View {
        let a11yLabel = control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
        let isDisabled = control.flags.contains(.disabled)
        return Button {
            emit(actionID: control.actionID, rowID: 0, from: list)
        } label: {
            HStack(spacing: Spacing.xs) {
                Text(control.key)
                    .font(Typography.font(.small, weight: .medium, design: .monospaced))
                    .foregroundStyle(isDisabled ? theme.roleColor(.textMuted).opacity(0.45) : theme.roleColor(.focus))
                if !compact {
                    Text(control.label)
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.roleColor(.textMuted).opacity(isDisabled ? 0.45 : 1))
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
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
        let showsQuickfixDetails = list.surface == .quickfix && !list.subtitle.isEmpty
        let hasTruncatingTitle = !showsQuickfixDetails && (list.flags.contains(.showCurrentArrow) || !list.statusLabel.isEmpty)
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
            if showsQuickfixDetails {
                Text(list.subtitle)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.chromeSecondaryFg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .anatomyPart("drawer.subtitle", text: list.subtitle, font: .body)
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
        .overlay {
            SecondaryClick {
                guard list.offer != 0 else { return }
                emit(actionID: "act_menu", rowID: row.id, from: list)
            }
            .accessibilityHidden(true)
        }
    }

    private func standardListBody(_ list: Wire.StructuredList) -> some View {
        let rows = state.rows
        let isSnapshot = list.surface == .snapshotDrawer
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: isSnapshot ? 0 : ListDrawerMetrics.rowGap) {
                    if let empty = list.empty {
                        emptyBody(empty, list: list)
                    } else {
                        let metaWidth = metaColumnWidth(for: rows, isSnapshot: isSnapshot)
                        let actionsWidth = isSnapshot ? actionsColumnWidth(for: rows) : 0
                        ForEach(rows.refs) { ref in
                            let row = rows[ref.index]
                            if row.flags.contains(.sectionHeader) {
                                drawerSectionHeader(row)
                                    .id(ref.id)
                            } else {
                                listRow(row, list: list, metaWidth: metaWidth, actionsWidth: actionsWidth)
                                    .id(ref.id)
                            }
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

    private func drawerSectionHeader(_ row: Wire.StructuredListRow) -> some View {
        HStack(spacing: Spacing.md) {
            Text(row.title)
                .font(Typography.font(.small, weight: .semibold))
                .textCase(.uppercase)
                .tracking(0.8)
                .foregroundStyle(theme.roleColor(.textMuted))
                .fixedSize()
            Rectangle()
                .fill(theme.roleColor(.border).opacity(0.28))
                .frame(height: Spacing.pixel)
        }
        .padding(.horizontal, ListDrawerMetrics.sideInset)
        .padding(.top, Spacing.sm)
        .padding(.bottom, Spacing.hairline)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func extensionProgressBar() -> some View {
        let reduceMotion = systemReduceMotion || motionPaused
        return TimelineView(.animation(paused: reduceMotion)) { context in
            let offset: CGFloat = reduceMotion
                ? 0
                : CGFloat((context.date.timeIntervalSinceReferenceDate * 0.8).truncatingRemainder(dividingBy: 1.0)) * 40
            Capsule()
                .fill(theme.roleColor(.border).opacity(0.28))
                .frame(width: 64, height: 3)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(theme.roleColor(.waiting))
                        .frame(width: 24, height: 3)
                        .offset(x: offset)
                }
                .clipped()
        }
        .accessibilityHidden(true)
    }

    private func listRow(_ row: Wire.StructuredListRow, list: Wire.StructuredList, metaWidth: CGFloat, actionsWidth: CGFloat = 0) -> some View {
        let isSnapshot = list.surface == .snapshotDrawer
        let keyed = isSnapshot && row.actions.contains { !$0.key.isEmpty }
        // A selectable row keeps its status in the action column when it has no buttons.
        let showsTrailingStatus = keyed || (isSnapshot && row.flags.contains(.actionable) && row.actions.isEmpty)
        let showsKey = list.focused && list.selectedID != 0
        let isQuickfix = list.surface == .quickfix
        let titleStep: Typography.Step = isQuickfix ? .emphasis : .body
        let showCurrentArrow = list.flags.contains(.showCurrentArrow)
        let isCurrent = showCurrentArrow && row.id == list.currentID
        let isSelected = (!list.flags.contains(.selectionOnlyWhenFocused) || list.focused) && row.id == list.selectedID
        let color = toneColor(row.tone)
        let marksEdge = row.flags.contains(.edgeMark) || isSelected
        let edgeColor = isSelected ? theme.roleColor(.focus) : (row.tone == .none ? theme.roleColor(.focus) : color)
        let useRowA11y = !row.subtitle.isEmpty || showCurrentArrow
        let accessibilityLbl = row.subtitle.isEmpty ? row.title : "\(row.title), \(row.subtitle)"
        let accessibilityVal = showsTrailingStatus ? row.meta : (isCurrent ? "current" : "")

        return HStack(spacing: Spacing.sm) {
            Button {
                emit(actionID: "visit", rowID: row.id, from: list)
            } label: {
                if isSnapshot {
                    HStack(alignment: .center, spacing: Spacing.md) {
                        leadingMark(row: row, showCurrentArrow: false, isCurrent: false, isSnapshot: true, color: color)
                        Text(row.title)
                            .font(Typography.font(.emphasis, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(row.flags.contains(.titleAccent) ? theme.roleColor(.focus) : theme.roleColor(.text))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(width: 195, alignment: .leading)
                            .anatomyPart("listRow.title", text: row.title, font: .emphasis)
                        if !showsTrailingStatus && !row.meta.isEmpty {
                            Text(row.meta)
                                .font(Typography.font(.body).monospacedDigit())
                                .foregroundStyle(row.tone == .none ? theme.roleColor(.textMuted) : color)
                                .lineLimit(1)
                                .frame(width: metaWidth, alignment: .leading)
                        }
                        if !keyed && row.glyph == .working {
                            extensionProgressBar()
                        }
                        if !row.subtitle.isEmpty {
                            Text(row.subtitle)
                                .font(Typography.font(.body))
                                .foregroundStyle(!keyed && row.tone == .error ? theme.roleColor(.failure) : theme.roleColor(.textMuted))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: Spacing.md)
                        if showsTrailingStatus && !row.meta.isEmpty {
                            Text(row.meta)
                                .font(Typography.font(.body))
                                .foregroundStyle(row.tone == .error ? theme.roleColor(.failure) : theme.roleColor(.text))
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                } else {
                    HStack(alignment: .center, spacing: Spacing.lg) {
                        leadingMark(row: row, showCurrentArrow: showCurrentArrow, isCurrent: isCurrent, isSnapshot: false, color: color)
                        Text(row.title)
                            .font(Typography.font(titleStep, weight: .medium))
                            .underline(isQuickfix)
                            .foregroundStyle(row.flags.contains(.titleAccent) ? theme.roleColor(.focus) : theme.roleColor(.text))
                            .lineLimit(1)
                            .truncationMode(row.flags.contains(.titleTruncateHead) ? .head : .tail)
                            .anatomyPart("listRow.title", text: row.title, font: titleStep)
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
                                        .font(Typography.font(.body, design: .monospaced).monospacedDigit())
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
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(OptionalRowAccessibility(enabled: useRowA11y, label: accessibilityLbl, value: accessibilityVal))
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if !row.actions.isEmpty || (isSnapshot && actionsWidth > 0) {
                HStack(spacing: Spacing.sm) {
                    ForEach(Array(row.actions.enumerated()), id: \.offset) { _, action in
                        let a11y = action.accessibilityLabel.isEmpty ? action.label : action.accessibilityLabel
                        Button {
                            emit(actionID: action.actionID, rowID: row.id, from: list)
                        } label: {
                            HStack(spacing: Spacing.sm) {
                                if keyed && showsKey && !action.key.isEmpty {
                                    Text(action.key).font(Typography.monospacedSmall)
                                }
                                Text(action.label).font(Typography.font(keyed ? .body : .small))
                            }
                            .foregroundStyle(theme.roleColor(.text))
                            .padding(.horizontal, Spacing.md)
                            .frame(height: keyed ? ListDrawerMetrics.pillHeight : 20)
                            .background(theme.roleColor(.surface), in: RoundedRectangle(cornerRadius: Radius.sm))
                            .overlay(
                                RoundedRectangle(cornerRadius: Radius.sm)
                                    .strokeBorder(theme.roleColor(.border).opacity(0.28), lineWidth: Spacing.pixel)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(action.flags.contains(.disabled))
                        .accessibilityLabel(a11y)
                    }
                }
                .frame(width: isSnapshot && !keyed && actionsWidth > 0 ? actionsWidth : nil, alignment: .trailing)
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, ListDrawerMetrics.sideInset)
        .padding(.vertical, isSnapshot ? 0 : Spacing.sm)
        .frame(minHeight: isSnapshot ? 28 : ListDrawerMetrics.rowHeight)
        .background {
            ZStack {
                if row.flags.contains(.tinted) {
                    Rectangle().fill(color.opacity(ListDrawerFill.tint))
                } else if isQuickfix {
                    Rectangle().fill(theme.editorFg.opacity(ListDrawerFill.row))
                }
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
        .overlay {
            SecondaryClick {
                guard list.offer != 0 else { return }
                emit(actionID: "act_menu", rowID: row.id, from: list)
            }
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func leadingMark(row: Wire.StructuredListRow, showCurrentArrow: Bool, isCurrent: Bool, isSnapshot: Bool, color: Color) -> some View {
        if showCurrentArrow {
            Text(isCurrent ? "→" : "")
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.accent)
                .frame(width: ListDrawerMetrics.iconWidth)
                .accessibilityHidden(true)
        } else if isSnapshot {
            Group {
                switch row.glyph {
                case .working:
                    StateMark(state: .working, color: theme.roleColor(.waiting))
                        .frame(width: Spacing.lg, height: Spacing.lg)
                case .waiting, .hint:
                    StateMark(state: .waiting, color: theme.roleColor(.waiting))
                        .frame(width: Spacing.md, height: Spacing.md)
                case .warning:
                    Image(systemName: "arrow.up")
                        .font(Typography.font(.small, weight: .bold))
                        .foregroundStyle(theme.roleColor(.warning))
                        .frame(width: Spacing.lg, height: Spacing.lg)
                case .failed, .error:
                    StateMark(state: .failed, color: theme.roleColor(.failure))
                        .frame(width: Spacing.lg, height: Spacing.lg)
                case .done:
                    Circle()
                        .fill(theme.roleColor(.done))
                        .frame(width: Spacing.md, height: Spacing.md)
                default:
                    Color.clear.frame(width: Spacing.lg, height: Spacing.lg)
                }
            }
            .frame(width: ListDrawerMetrics.iconWidth, alignment: .center)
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
        let filterOffer = state.filterOffer
        EmptyListHeader(empty: empty, textColor: theme.editorFg, mutedColor: theme.treeMutedFg)
            .padding(.leading, ListDrawerMetrics.sideInset)
            .padding(.trailing, EmptyStateMetrics.trailingInset)
            .padding(.top, EmptyStateMetrics.inset)
            .padding(.bottom, EmptyStateMetrics.whyToActions)
        EmptyListActions(
            empty: empty, textColor: theme.editorFg, accentColor: theme.accent,
            selectionColor: theme.treeSelectionBg.opacity(0.4),
            showsSelectionEdge: true,
            leadingInset: ListDrawerMetrics.sideInset,
            isActionEnabled: { action in
                list.surface != .snapshotDrawer || action.id != "clear_filter" || filterOffer != nil
            }
        ) { action in
            if list.surface == .snapshotDrawer && action.id == "clear_filter" {
                finishQuery(action.id, from: list, filterOffer: filterOffer)
            } else {
                emit(actionID: action.id, rowID: 0, from: list)
            }
        }
        .id(filterOffer)
    }

    private func metaColumnWidth(for rows: StructuredListState.Rows, isSnapshot: Bool = false) -> CGFloat {
        let font = isSnapshot
            ? NSFont.monospacedDigitSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
            : NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)
        let widest = rows.reduce(CGFloat(0)) { widest, row in
            guard !row.meta.isEmpty else { return widest }
            return max(widest, ceil((row.meta as NSString).size(withAttributes: [.font: font]).width))
        }
        return isSnapshot && widest > 0 ? widest + Spacing.xs : widest
    }

    private func actionsColumnWidth(for rows: StructuredListState.Rows) -> CGFloat {
        let font = NSFont.systemFont(ofSize: Typography.Step.small.rawValue, weight: .regular)
        return rows.reduce(0) { widest, row in
            guard !row.actions.isEmpty, !row.actions.contains(where: { !$0.key.isEmpty }) else { return widest }
            let labelsWidth = row.actions.reduce(CGFloat(0)) { sum, action in
                sum + ceil((action.label as NSString).size(withAttributes: [.font: font]).width) + Spacing.md * 2
            }
            let gapsWidth = CGFloat(max(row.actions.count - 1, 0)) * Spacing.sm
            return max(widest, labelsWidth + gapsWidth)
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
        case .supervisor: "square.stack.3d.up"
        case .buffer: "doc.text"
        case .agentSession: "sparkles"
        case .lsp: "curlybraces"
        case .service: "gearshape"
        case .worker: "circle.hexagongrid"
        case .gitModified: "pencil.circle.fill"
        case .gitAdded: "plus.circle.fill"
        case .gitDeleted: "minus.circle.fill"
        case .gitRenamed: "arrow.right.circle.fill"
        case .gitCopied: "doc.on.doc"
        case .gitUntracked: "questionmark.circle"
        case .gitConflicted: "exclamationmark.circle.fill"
        }
    }

    private func emit(actionID: String, rowID: UInt64, from presented: Wire.StructuredList) {
        let current = state.list
        let isInstallerClose = presented.surface == .installOutput && rowID == 0 && actionID == "close"
        // A committed snapshot row carries its own coordinates. The Editor decides
        // whether the original intent is still authorized after the visible rows change.
        let isSnapshotRow = presented.surface == .snapshotDrawer && rowID != 0
        guard isInstallerClose || isSnapshotRow || current.offer == presented.offer else { return }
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

private struct SidebarSelectionRevealKey: Equatable {
    let focused: Bool
    let selectedID: UInt64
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
        .overlay {
            SecondaryClick {
                guard list.offer != 0 else { return }
                send("act_menu", row.id, nil, nil)
            }
            .accessibilityHidden(true)
        }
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

private struct ExtensionRowHoverTracker: NSViewRepresentable {
    let onHoverChange: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onHoverChange = onHoverChange
        view.refreshTrackingArea()
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.onHoverChange = onHoverChange
        view.refreshTrackingArea()
    }

    final class TrackingView: NSView {
        var onHoverChange: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?
        private var isHovering = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func refreshTrackingArea() {
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            refreshTrackingArea()
        }

        override func mouseEntered(with event: NSEvent) {
            guard !isHovering else { return }
            isHovering = true
            onHoverChange?(true)
        }

        override func mouseExited(with event: NSEvent) {
            guard isHovering else { return }
            isHovering = false
            onHoverChange?(false)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil && isHovering {
                isHovering = false
                let callback = onHoverChange
                DispatchQueue.main.async { callback?(false) }
            }
        }
    }
}

private struct ExtensionRowHoverButton: View {
    let systemName: String
    let fg: Color
    let tooltip: String
    let accessibilityLabel: String
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.motionPaused) private var motionPaused

    private var animateHover: Bool { !reduceMotion && !motionPaused }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(Typography.font(.small, weight: .medium))
                .foregroundStyle(isDisabled ? fg.opacity(0.4) : fg.opacity(isHovered ? 1 : 0.8))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(fg.opacity(isHovered && !isDisabled ? 0.08 : 0))
                )
                .animation(
                    animateHover ? .easeInOut(duration: 0.11) : nil,
                    value: isHovered
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
        .onHover { hovering in
            if animateHover {
                withAnimation(.easeInOut(duration: 0.11)) {
                    isHovered = hovering
                }
            } else {
                isHovered = hovering
            }
        }
        .pointingHandCursor(isEnabled: !isDisabled)
    }
}

/// Places extension approval actions on a single split row when they fit (leading flush-left,
/// trailing flush-right) and wraps them left-to-right across rows when the sidebar narrows.
package struct ExtensionApprovalActionsLayout: Layout {
    package let horizontalSpacing: CGFloat
    package let verticalSpacing: CGFloat
    package let leadingCount: Int

    package init(horizontalSpacing: CGFloat, verticalSpacing: CGFloat, leadingCount: Int) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
        self.leadingCount = leadingCount
    }

    package func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let placement = computePlacement(maxWidth: maxWidth, subviews: subviews)
        let height = placement.rows.reduce(CGFloat(0)) { $0 + $1.height }
            + CGFloat(max(0, placement.rows.count - 1)) * verticalSpacing
        let width: CGFloat
        if placement.isSingleSplitRow, maxWidth.isFinite, maxWidth > 0 {
            width = maxWidth
        } else {
            width = placement.rows.map(\.width).max() ?? 0
        }
        return CGSize(width: min(width, maxWidth.isFinite && maxWidth > 0 ? maxWidth : width), height: height)
    }

    package func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placement = computePlacement(maxWidth: bounds.width, subviews: subviews)
        guard !placement.rows.isEmpty else { return }

        if placement.isSingleSplitRow, let row = placement.rows.first {
            let split = min(max(0, leadingCount), row.items.count)
            var x = bounds.minX
            for item in row.items[..<split] {
                item.subview.place(
                    at: CGPoint(x: x, y: bounds.minY + (row.height - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            let trailing = row.items[split...]
            let trailingWidth = trailing.reduce(CGFloat(0)) { $0 + $1.size.width }
                + CGFloat(max(0, trailing.count - 1)) * horizontalSpacing
            var tx = bounds.maxX - trailingWidth
            for item in trailing {
                item.subview.place(
                    at: CGPoint(x: tx, y: bounds.minY + (row.height - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size)
                )
                tx += item.size.width + horizontalSpacing
            }
            return
        }

        var y = bounds.minY
        for row in placement.rows {
            var x = bounds.minX
            for item in row.items {
                item.subview.place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private struct Placement {
        let rows: [Row]
        let isSingleSplitRow: Bool
    }

    private func computePlacement(maxWidth: CGFloat, subviews: Subviews) -> Placement {
        let limit = maxWidth.isFinite && maxWidth > 0 ? maxWidth : .infinity
        let items: [RowItem] = subviews.map { subview in
            let natural = subview.sizeThatFits(.unspecified)
            let cappedWidth = limit.isFinite ? min(natural.width, limit) : natural.width
            return RowItem(subview: subview, size: CGSize(width: cappedWidth, height: natural.height))
        }
        guard !items.isEmpty else {
            return Placement(rows: [], isSingleSplitRow: false)
        }

        let singleRowWidth = items.reduce(CGFloat(0)) { $0 + $1.size.width }
            + CGFloat(max(0, items.count - 1)) * horizontalSpacing
        if !limit.isFinite || singleRowWidth <= limit {
            let maxHeight = items.map(\.size.height).max() ?? 0
            return Placement(rows: [Row(items: items, width: singleRowWidth, height: maxHeight)], isSingleSplitRow: true)
        }

        var rows: [Row] = []
        var current = Row()
        for item in items {
            let needed = current.items.isEmpty ? item.size.width : current.width + horizontalSpacing + item.size.width
            if !current.items.isEmpty && needed > limit {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? item.size.width : current.width + horizontalSpacing + item.size.width
            current.height = max(current.height, item.size.height)
            current.items.append(item)
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return Placement(rows: rows, isSingleSplitRow: false)
    }
}

extension StructuredListView {
    package static func sidebarFocusKind(for placement: UInt8) -> NativePanelFocusKind? {
        switch Wire.StructuredListPlacement(rawValue: placement) {
        case .sidebar: .sidebar
        case .sidebarRight: .trailingSidebar
        default: nil
        }
    }

    /// Stable cross-refresh identity for a row control.
    package static func rowStableID(
        surface: Wire.StructuredListSurface,
        actionID: String,
        row: Wire.StructuredListRow
    ) -> String {
        switch surface {
        case .observatory:
            return "row:\(actionID):\(row.subtitle)"
        case .editTimeline:
            return "row:review_file:\(row.title)"
        default:
            return "row:\(actionID):\(row.title)\u{0}\(row.subtitle)"
        }
    }

    /// Ordered enabled keyboard-focusable controls for sidebar or strip placement.
    package static func keyboardTargets(
        for list: Wire.StructuredList,
        rows: StructuredListState.Rows
    ) -> [StructuredListKeyboardTarget] {
        var targets: [StructuredListKeyboardTarget] = []
        let isSidebar = sidebarFocusKind(for: list.placement) != nil
        let toolbarActionIDs = list.surface == .extensionSidebar
            ? Set(list.controls.filter { $0.kind == .toolbar }.map(\.actionID))
            : []
        if isSidebar {
            for hint in list.hints where !hint.actionID.isEmpty && !toolbarActionIDs.contains(hint.actionID) {
                targets.append(StructuredListKeyboardTarget(
                    stableID: "hint:\(hint.actionID)",
                    actionID: hint.actionID,
                    rowID: 0,
                    accessibilityLabel: hint.accessibilityLabel.isEmpty ? hint.label : hint.accessibilityLabel
                ))
            }
        }
        if isSidebar {
            for control in list.controls where control.kind == .filter && !control.flags.contains(.disabled) {
                if control.actionID == "set_query" && !(control.flags.contains(.active) || !control.value.isEmpty) {
                    continue
                }
                targets.append(StructuredListKeyboardTarget(
                    stableID: "filter:\(control.actionID)",
                    actionID: control.actionID,
                    rowID: 0,
                    accessibilityLabel: control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                ))
            }
        }
        let toolbar = list.controls.filter { $0.kind == .toolbar && !$0.flags.contains(.disabled) }
        for control in toolbar {
            targets.append(StructuredListKeyboardTarget(
                stableID: "toolbar:\(control.actionID)",
                actionID: control.actionID,
                rowID: 0,
                accessibilityLabel: control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
            ))
        }

        if list.placement == Wire.StructuredListPlacement.strip.rawValue {
            guard list.status != .empty else { return targets }
            for ref in rows.refs {
                let row = rows[ref.index]
                targets.append(StructuredListKeyboardTarget(
                    stableID: rowStableID(surface: list.surface, actionID: "review_file", row: row),
                    actionID: "review_file",
                    rowID: row.id,
                    accessibilityLabel: "Review \(row.title)"
                ))
            }
            return targets
        }

        for ref in rows.refs {
            let row = rows[ref.index]
            if row.flags.contains(.expandable) {
                let isExpanded = row.flags.contains(.expanded)
                targets.append(StructuredListKeyboardTarget(
                    stableID: rowStableID(surface: list.surface, actionID: "toggle", row: row),
                    actionID: "toggle",
                    rowID: row.id,
                    accessibilityLabel: isExpanded ? "Collapse \(row.title)" : "Expand \(row.title)"
                ))
            }
            if !row.flags.contains(.sectionHeader) {
                targets.append(StructuredListKeyboardTarget(
                    stableID: rowStableID(surface: list.surface, actionID: "visit", row: row),
                    actionID: "visit",
                    rowID: row.id,
                    accessibilityLabel: row.subtitle.isEmpty ? row.title : "\(row.title), \(row.subtitle)"
                ))
            }
            for control in row.actions where control.kind == .rowAction && !control.flags.contains(.disabled) {
                targets.append(StructuredListKeyboardTarget(
                    stableID: rowStableID(surface: list.surface, actionID: control.actionID, row: row),
                    actionID: control.actionID,
                    rowID: row.id,
                    accessibilityLabel: control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                ))
            }
        }
        if isSidebar {
            for control in list.controls where control.kind == .footer && !control.flags.contains(.disabled) {
                targets.append(StructuredListKeyboardTarget(
                    stableID: "footer:\(control.actionID)",
                    actionID: control.actionID,
                    rowID: control.actionID == "open_split_menu" ? list.selectedID : 0,
                    accessibilityLabel: control.accessibilityLabel.isEmpty ? control.label : control.accessibilityLabel
                ))
            }
        }
        return targets
    }
}

private struct StructuredListKeyboardHost: NSViewRepresentable {
    let state: StructuredListState
    let kind: NativePanelFocusKind
    let focusPolicy: (any EditorFocusControlling)?
    let sendAction: ViewActionHandler<StructuredListView.Action>?

    func makeNSView(context: Context) -> StructuredListKeyboardResponder {
        let view = StructuredListKeyboardResponder()
        view.configure(
            state: state,
            kind: kind,
            focusPolicy: focusPolicy,
            sendAction: sendAction
        )
        return view
    }

    func updateNSView(_ nsView: StructuredListKeyboardResponder, context: Context) {
        nsView.configure(
            state: state,
            kind: kind,
            focusPolicy: focusPolicy,
            sendAction: sendAction
        )
    }

    static func dismantleNSView(_ nsView: StructuredListKeyboardResponder, coordinator: ()) {
        nsView.unregisterFromPolicy()
    }
}

@MainActor
package final class StructuredListKeyboardResponder: NSView, NativePanelFocusResponder {
    private var state: StructuredListState?
    private var kind: NativePanelFocusKind = .sidebar
    private weak var focusPolicy: (any EditorFocusControlling)?
    private var sendAction: ViewActionHandler<StructuredListView.Action>?
    private var focusedEntry: (surface: Wire.StructuredListSurface, instanceID: UInt64, offer: UInt64, target: StructuredListKeyboardTarget)?
    private weak var registeredFilterField: NSTextField?
    private var filterFieldEndEditingObserver: NSObjectProtocol?
    private var lastQueryControlActive = false
    private var pendingFilterFocusTask: Task<Void, Never>?

    isolated deinit {
        pendingFilterFocusTask?.cancel()
        if let observer = filterFieldEndEditingObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override package var acceptsFirstResponder: Bool { true }

    package var hasFocusableControls: Bool { !focusableTargets.isEmpty }

    package var focusableTargets: [StructuredListKeyboardTarget] {
        guard let state, sendAction != nil, state.list.offer != 0 else { return [] }
        return StructuredListView.keyboardTargets(for: state.list, rows: state.rows)
    }

    package var extensionRailFocusOffer: UInt64? {
        state.flatMap { Self.extensionRailOffer(for: $0.list) }
    }

    package static func isStockSessions(_ list: Wire.StructuredList) -> Bool {
        // Sessions shares surface 7 but has a reserved, deterministic instance ID.
        list.surface == .extensionSidebar && list.instanceID == 726_079_627_764_575_566
    }

    package static func extensionRailOffer(for list: Wire.StructuredList) -> UInt64? {
        guard list.surface == .extensionSidebar, !isStockSessions(list), list.offer != 0 else { return nil }
        return list.offer
    }

    func configure(
        state: StructuredListState,
        kind: NativePanelFocusKind,
        focusPolicy: (any EditorFocusControlling)?,
        sendAction: ViewActionHandler<StructuredListView.Action>?
    ) {
        if self.focusPolicy !== focusPolicy || self.kind != kind {
            releaseRegisteredFilterField()
            lastQueryControlActive = false
            self.focusPolicy?.unregisterNativePanel(self, kind: self.kind)
        }
        if self.state !== state {
            releaseRegisteredFilterField()
            lastQueryControlActive = false
            self.state?.focusedKeyboardTarget = nil
        }
        self.state = state
        self.kind = kind
        self.focusPolicy = focusPolicy
        self.sendAction = sendAction
        focusPolicy?.registerNativePanel(self, kind: kind)

        let queryControl = state.list.controls.first { $0.kind == .filter && $0.actionID == "set_query" }
        let queryActive = queryControl?.flags.contains(.active) ?? false
        let filterVisible = queryActive || !(queryControl?.value.isEmpty ?? true)
        if !queryActive {
            releaseRegisteredFilterField()
        } else if let field = registeredFilterField,
                  !filterVisible || field.window == nil || field.isHiddenOrHasHiddenAncestor {
            releaseRegisteredFilterField()
        }

        if queryActive && !lastQueryControlActive && state.list.focused {
            state.requestFilterFocus()
            pendingFilterFocusTask?.cancel()
            pendingFilterFocusTask = nil
            if !focusHostedTextField() {
                pendingFilterFocusTask = Task { @MainActor [weak self] in
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    self?.focusHostedTextFieldIfFilterActive()
                }
            }
        }
        lastQueryControlActive = queryActive

        let targets = StructuredListView.keyboardTargets(for: state.list, rows: state.rows)
        _ = reconcileFocus(targets: targets, offer: state.list.offer)
    }

    func unregisterFromPolicy() {
        lastQueryControlActive = false
        releaseRegisteredFilterField()
        focusPolicy?.unregisterNativePanel(self, kind: kind)
    }

    @discardableResult
    package func reconcileFocus(
        targets: [StructuredListKeyboardTarget],
        offer: UInt64
    ) -> StructuredListKeyboardTarget? {
        guard let current = focusedEntry, let state else { return nil }
        guard current.surface == state.list.surface,
              current.instanceID == state.list.instanceID else {
            focusedEntry = nil
            state.focusedKeyboardTarget = nil
            return nil
        }
        if offer == current.offer {
            if targets.contains(current.target) {
                return current.target
            }
            focusedEntry = nil
            state.focusedKeyboardTarget = nil
            return nil
        }
        let allowsCrossOfferReconcile =
            current.target.rowID == 0
            || state.list.surface == .observatory
            || state.list.surface == .editTimeline
        if allowsCrossOfferReconcile {
            let matches = targets.filter { $0.stableID == current.target.stableID }
            if matches.count == 1 {
                let matched = matches[0]
                focusedEntry = (surface: state.list.surface, instanceID: state.list.instanceID, offer: offer, target: matched)
                state.focusedKeyboardTarget = matched
                return matched
            }
        }
        focusedEntry = nil
        state.focusedKeyboardTarget = nil
        return nil
    }

    package func enterPanelFocus(fromEnd: Bool) {
        guard let state else { return }
        let targets = StructuredListView.keyboardTargets(for: state.list, rows: state.rows)
        guard !targets.isEmpty else {
            exitPanelFocus()
            return
        }
        focus(fromEnd ? targets[targets.count - 1] : targets[0], in: state)
    }

    /// A committed handoff starts at the selected row unless this offer already has local focus.
    package func enterCommittedRailFocus(targets: [StructuredListKeyboardTarget]) {
        guard let state,
              reconcileFocus(targets: targets, offer: state.list.offer) == nil,
              let target = targets.first(where: { $0.rowID == state.list.selectedID && $0.actionID == "visit" })
                  ?? targets.first else { return }
        focus(target, in: state)
    }

    private func focus(_ target: StructuredListKeyboardTarget, in state: StructuredListState) {
        focusedEntry = (surface: state.list.surface, instanceID: state.list.instanceID, offer: state.list.offer, target: target)
        state.focusedKeyboardTarget = target
    }

    package func exitPanelFocus() {
        pendingFilterFocusTask?.cancel()
        pendingFilterFocusTask = nil
        focusedEntry = nil
        state?.focusedKeyboardTarget = nil
    }

    override package func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            focusPolicy?.registerNativePanel(self, kind: kind)
        } else {
            lastQueryControlActive = false
            releaseRegisteredFilterField()
            focusPolicy?.unregisterNativePanel(self, kind: kind)
        }
    }

    override package func keyDown(with event: NSEvent) {
        guard let state else { return }
        let targets = StructuredListView.keyboardTargets(for: state.list, rows: state.rows)
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if event.keyCode == 97, mods.intersection([.command, .control, .option]).isEmpty {
            _ = focusPolicy?.cycleNativePanelFocus(reverse: mods.contains(.shift))
            return
        }
        if extensionRailFocusOffer != nil,
           event.keyCode == 49 || (event.keyCode == 53 && mods.isEmpty) {
            // Space belongs to the scoped keymap (including held-Space), not activation.
            _ = focusPolicy?.routeExtensionCardKey(event, from: self)
            return
        }
        if event.keyCode == 53, mods.isEmpty {
            let queryControl = state.list.controls.first { $0.kind == .filter && $0.actionID == "set_query" }
            if queryControl?.flags.contains(.active) == true, state.list.offer != 0 {
                state.requestClearPendingQuery()
                sendAction?(.trigger(
                    surface: state.list.surface,
                    offer: state.list.offer,
                    actionID: "clear_filter",
                    rowID: 0
                ))
            }
            releaseRegisteredFilterField()
            focusPolicy?.returnFocusFromNativePanel()
            return
        }
        if mods.isEmpty,
           state.list.offer != 0,
           let chars = event.charactersIgnoringModifiers,
           !chars.isEmpty,
           let hint = state.list.hints.first(where: { !$0.actionID.isEmpty && $0.key == chars }) {
            sendAction?(.trigger(
                surface: state.list.surface,
                offer: state.list.offer,
                actionID: hint.actionID,
                rowID: 0
            ))
            return
        }
        guard !targets.isEmpty else { return }
        switch event.keyCode {
        case 48: // Tab / Shift+Tab
            moveFocus(by: mods.contains(.shift) ? -1 : 1, in: targets, offer: state.list.offer)
        case 125, 124: // Down / Right
            moveFocus(by: 1, in: targets, offer: state.list.offer)
        case 126, 123: // Up / Left
            moveFocus(by: -1, in: targets, offer: state.list.offer)
        case 36, 76, 49: // Return / Enter / Space
            guard state.list.offer != 0,
                  let resolved = reconcileFocus(targets: targets, offer: state.list.offer)
            else { return }
            if resolved.actionID == "set_query" {
                state.requestFilterFocus()
                focusHostedTextField()
                return
            }
            sendAction?(.trigger(
                surface: state.list.surface,
                offer: state.list.offer,
                actionID: resolved.actionID,
                rowID: resolved.rowID
            ))
        default:
            if extensionRailFocusOffer != nil {
                _ = focusPolicy?.routeExtensionCardKey(event, from: self)
            }
        }
    }

    override package func keyUp(with event: NSEvent) {
        if extensionRailFocusOffer == nil || focusPolicy?.routeExtensionCardKey(event, from: self) != true {
            super.keyUp(with: event)
        }
    }

    private func releaseRegisteredFilterField() {
        pendingFilterFocusTask?.cancel()
        pendingFilterFocusTask = nil
        if let observer = filterFieldEndEditingObserver {
            NotificationCenter.default.removeObserver(observer)
            filterFieldEndEditingObserver = nil
        }
        if let field = registeredFilterField {
            registeredFilterField = nil
            focusPolicy?.unregisterLocalTextField(field)
        }
    }

    private func handleFilterFieldDidEndEditing(movement: NSTextMovement?) {
        let activeState = state
        let queryControl = activeState?.list.controls.first { $0.kind == .filter && $0.actionID == "set_query" }
        let wasActive = queryControl?.flags.contains(.active) ?? false
        let offer = activeState?.list.offer ?? 0
        let surface = activeState?.list.surface

        releaseRegisteredFilterField()

        guard wasActive, offer != 0, let surface else { return }
        if movement == .cancel {
            activeState?.requestClearPendingQuery()
        }
        let actionID = (movement == .cancel) ? "clear_filter" : "finish_filter"
        sendAction?(.trigger(surface: surface, offer: offer, actionID: actionID, rowID: 0))
    }

    private func focusHostedTextFieldIfFilterActive() {
        pendingFilterFocusTask = nil
        guard let state, state.list.focused else { return }
        let queryControl = state.list.controls.first { $0.kind == .filter && $0.actionID == "set_query" }
        guard queryControl?.flags.contains(.active) == true else { return }
        _ = focusHostedTextField()
    }

    @discardableResult
    private func focusHostedTextField() -> Bool {
        var root: NSView? = self
        while let parent = root?.superview {
            root = parent
            if let field = Self.findEditableTextField(in: parent) {
                pendingFilterFocusTask?.cancel()
                pendingFilterFocusTask = nil
                if registeredFilterField !== field {
                    releaseRegisteredFilterField()
                    registeredFilterField = field
                    filterFieldEndEditingObserver = NotificationCenter.default.addObserver(
                        forName: NSControl.textDidEndEditingNotification,
                        object: field,
                        queue: .main
                    ) { [weak self] notification in
                        let movement = (notification.userInfo?["NSTextMovement"] as? Int)
                            .flatMap(NSTextMovement.init(rawValue:))
                        MainActor.assumeIsolated {
                            self?.handleFilterFieldDidEndEditing(movement: movement)
                        }
                    }
                }
                focusPolicy?.registerLocalTextField(field, wantsFocus: true)
                return true
            }
        }
        return false
    }

    private static func findEditableTextField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField,
           field.isEditable,
           !field.isHiddenOrHasHiddenAncestor {
            return field
        }
        for subview in view.subviews {
            if let field = findEditableTextField(in: subview) {
                return field
            }
        }
        return nil
    }

    private func moveFocus(
        by delta: Int,
        in targets: [StructuredListKeyboardTarget],
        offer: UInt64
    ) {
        let chosen: StructuredListKeyboardTarget
        if let resolved = reconcileFocus(targets: targets, offer: offer),
           let idx = targets.firstIndex(of: resolved) {
            let next = (idx + delta + targets.count) % targets.count
            chosen = targets[next]
        } else {
            chosen = delta >= 0 ? targets[0] : targets[targets.count - 1]
        }
        if let state { focus(chosen, in: state) }
    }
}
