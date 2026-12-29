/// Native picker. Popups preserve their top-centred panel and preview; the file
/// switcher uses the shell's bottom drawer slot with the same list and query.

import SwiftUI
import MingaProtocol

public struct PickerOverlay: View {
    public enum Action: Equatable, Sendable {
        case queryChanged(generation: UInt32, editSequence: UInt32, text: String)
        case activateItem(generation: UInt32, activationID: UInt32)
        case openActMenu(generation: UInt32, activationID: UInt32)
        /// The result rows the list shows for one picker generation. The BEAM pages the picker by `rows`.
        case fitChanged(generation: UInt32, rows: UInt16)
    }

    /// The row fit of the open picker: how many result rows its list shows.
    struct Fit: Equatable {
        let generation: UInt32
        let rows: UInt16
    }

    public init(state: PickerState, sendAction: ViewActionHandler<Action>?, sendKey: (@MainActor (UInt32, UInt8) -> Void)? = nil, drawerAvailableHeight: CGFloat? = nil) {
        self.state = state
        self.sendAction = sendAction
        self.sendKey = sendKey
        self.drawerAvailableHeight = drawerAvailableHeight
    }
    public let state: PickerState
    @Environment(\.themeColors) private var theme

    public let sendAction: ViewActionHandler<Action>?
    private let sendKey: (@MainActor (UInt32, UInt8) -> Void)?
    private let drawerAvailableHeight: CGFloat?
    private var isDrawer: Bool { drawerAvailableHeight != nil }
    @State private var drawerViewport: CGRect = .zero

    private let panelWidth: CGFloat = 740
    /// Where a row's label starts when no active dot column is reserved.
    static let rowTextLeading: CGFloat = Spacing.lg + 14 + Spacing.sm
    static let itemHeight: CGFloat = 25
    /// Status rows stack their description under the label so readiness and plan usage get the full row width.
    static let stackedItemHeight: CGFloat = 48
    /// A section header names the group of the rows below it (28 pt in Switcher drawer, 24 pt in popup).
    static let sectionHeaderHeight: CGFloat = 28
    static let popupSectionHeaderHeight: CGFloat = 24
    /// Height of a compact group notice row drawn once under a matching group header.
    static let groupNoticeHeight: CGFloat = 28
    /// Bottom Switcher drawer rows share the unified ListDrawerMetrics row pitch.
    static let drawerItemHeight: CGFloat = ListDrawerMetrics.rowHeight

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var accessibilityFocus: PickerAccessibilityFocus?

    private var animDuration: Double {
        reduceMotion ? 0 : 0.1
    }

    public var body: some View {
        if state.visible && state.switcherVisible == isDrawer {
            Group {
                if let drawerAvailableHeight {
                    switcherDrawer(availableHeight: drawerAvailableHeight)
                } else {
                    popupPanel
                }
            }
            .transition(.opacity.animation(.easeInOut(duration: animDuration)))
            .onAppear {
                updateAccessibilityFocus()
            }
            .onChange(of: state.visible) { _, _ in
                updateAccessibilityFocus()
            }
            .onChange(of: state.effectiveSelectedIndex) { _, _ in
                updateAccessibilityFocus()
            }
            .onChange(of: currentActivationGeneration) { _, _ in
                updateAccessibilityFocus()
            }
        }
    }

    private var popupPanel: some View {
        GeometryReader { geo in
            let isNarrow = geo.size.width < 760
            let panelW = min(panelWidth, max(geo.size.width - 40, 280))
            ZStack(alignment: .top) {
                if state.empty == nil {
                    theme.overlayScrim
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        searchField

                        Rectangle()
                            .fill(theme.roleColor(.border).opacity(0.28))
                            .frame(height: Spacing.pixel)

                        let totalItemsHeight = Self.listContentHeight(state.items, rowLayout: state.rowLayout, groupNotices: state.groupNotices)
                        let maxHeight = max(geo.size.height - 116, 160)
                        let listHeight = min(totalItemsHeight, maxHeight)
                        resultsList(maxListHeight: listHeight, isNarrow: isNarrow)
                            .padding(.bottom, state.empty == nil && state.hints.isEmpty && !state.hasPreview ? Spacing.xs : 0)
                            .onChange(of: Self.fit(state, listHeight: listHeight), initial: true) { _, fit in
                                guard let fit else { return }
                                sendAction?(.fitChanged(generation: fit.generation, rows: fit.rows))
                            }
                        if state.hasPreview && !state.previewLines.isEmpty {
                            Rectangle()
                                .fill(theme.roleColor(.border).opacity(0.28))
                                .frame(height: Spacing.pixel)
                            previewPanel(maxHeight: geo.size.height * 0.18)
                        }
                        if state.empty == nil && !state.hints.isEmpty {
                            popupFooter
                        }
                    }
                    .frame(width: panelW)
                    .background(theme.roleColor(.surface))
                    .clipShape(RoundedRectangle(cornerRadius: Radius.lg))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.lg)
                            .strokeBorder(theme.roleColor(.border).opacity(0.55), lineWidth: Spacing.pixel)
                    )
                    .shadow(
                        color: state.empty == nil ? theme.overlayShadow : .clear,
                        radius: state.empty == nil ? 14 : 0,
                        y: state.empty == nil ? 6 : 0
                    )
                    .anatomyPart("picker.panel", enabled: state.empty != nil)
                    .padding(.top, Spacing.panel)

                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var popupFooter: some View {
        let rightWords: Set<String> = ["move", "close"]
        let leftHints = state.hints.filter { !rightWords.contains($0.word) }
        let rightHints = state.hints.filter { rightWords.contains($0.word) }

        return HStack(spacing: Spacing.lg) {
            HStack(spacing: Spacing.xl) {
                ForEach(Array(leftHints.enumerated()), id: \.offset) { _, hint in
                    popupHintPair(hint)
                }
            }
            Spacer(minLength: Spacing.lg)
            HStack(spacing: Spacing.xl) {
                ForEach(Array(rightHints.enumerated()), id: \.offset) { _, hint in
                    popupHintPair(hint)
                }
            }
        }
        .padding(.horizontal, Spacing.lg)
        .frame(height: 26)
        .background(theme.roleColor(.surfaceBar))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.roleColor(.border).opacity(0.28))
                .frame(height: Spacing.pixel)
        }
    }

    private func popupHintPair(_ hint: Wire.KeyHint) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(hint.keys)
                .font(Typography.font(.small, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.roleColor(.focus))
            Text(hint.word)
                .font(Typography.font(.small))
                .foregroundStyle(theme.roleColor(.textMuted))
        }
        .fixedSize()
        .accessibilityLabel("\(hint.word) \(hint.keys)")
    }

    private func switcherDrawer(availableHeight: CGFloat) -> some View {
        let height = max(availableHeight * ListDrawerMetrics.defaultShare, ListDrawerMetrics.minimumHeight)
        return VStack(spacing: 0) {
            Rectangle()
                .fill(theme.popupBorder)
                .frame(height: Spacing.pixel)
                .anatomyPart("drawer.divider")
            switcherHeader
            resultsList(maxListHeight: height - ListDrawerMetrics.headerHeight - Spacing.pixel - Spacing.sm, isNarrow: false)
                .padding(.top, Spacing.sm)
                .frame(maxHeight: .infinity, alignment: .top)
                .onChange(of: drawerFit, initial: true) { _, fit in
                    guard let fit else { return }
                    sendAction?(.fitChanged(generation: fit.generation, rows: fit.rows))
                }
        }
        .frame(height: height)
        .background(theme.popupBg)
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(pickerTitle)
    }

    private var drawerFit: Fit? {
        guard state.activationGeneration > 0 else { return nil }
        let rows = Self.visibleDrawerRows(state.items, viewport: drawerViewport)
        guard rows > 0 else { return nil }
        return Fit(generation: state.activationGeneration, rows: UInt16(clamping: rows))
    }

    /// Count whole rows in the actual scrolled viewport, excluding section headings.
    static func visibleDrawerRows(_ items: [PickerItem], viewport: CGRect) -> Int {
        guard viewport.height > 0 else { return 0 }
        var top: CGFloat = 0
        var count = 0
        for index in items.indices {
            if index > 0 { top += ListDrawerMetrics.rowGap }
            top += headerHeight(items, at: index, isDrawer: true)
            let bottom = top + drawerItemHeight
            if top >= viewport.minY - 0.5 && bottom <= viewport.maxY + 0.5 {
                count += 1
            }
            if bottom > viewport.maxY { break }
            top = bottom
        }
        return count
    }

    private var switcherHeader: some View {
        SwitcherHeaderLayout(
            headerHeight: ListDrawerMetrics.headerHeight,
            preferredInset: ListDrawerMetrics.sideInset,
            preferredGap: ListDrawerMetrics.headerGap,
            compactGap: Spacing.xs
        ) {
            Text("\(pickerTitle) ›")
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.accent)
                .lineLimit(1)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()
                .accessibilityLabel(Text(verbatim: "\(pickerTitle) ›"))
                .anatomyPart("drawer.title", text: "\(pickerTitle) ›", font: .emphasis)
            if !state.modePrefix.isEmpty {
                modePrefixBadge
                    .lineLimit(1)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                    .accessibilityLabel(Text(verbatim: "Picker mode \(state.modePrefix)"))
                    .anatomyPart("drawer.modePrefix", text: "[\(state.modePrefix)]")
            }
            if !state.listKeys {
                queryField
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 22, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background {
                        Color.clear
                            .anatomyPart("prompt.query", text: state.query)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .layoutValue(key: SwitcherHeaderPart.self, value: .query)
            }
            Text("\(state.filteredCount) of \(state.totalCount)")
                .font(Typography.font(.body))
                .foregroundStyle(theme.popupSecondaryFg)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()
                .accessibilityLabel(Text(verbatim: "\(state.filteredCount) of \(state.totalCount)"))
                .anatomyPart("drawer.count", text: "\(state.filteredCount) of \(state.totalCount)", font: .body)
            Spacer(minLength: 0)
                .layoutValue(key: SwitcherHeaderPart.self, value: .spacer)
            ViewThatFits(in: .horizontal) {
                switcherHints(compact: false)
                switcherHints(compact: true)
                ScrollView(.horizontal) {
                    switcherHints(compact: true)
                }
                .scrollIndicators(.hidden)
                .frame(minWidth: 0, maxWidth: .infinity)
                .clipped()
            }
            .anatomyPart("drawer.hints")
            .layoutValue(key: SwitcherHeaderPart.self, value: .hints)
        }
        .frame(height: ListDrawerMetrics.headerHeight)
        .background(theme.popupFg.opacity(ListDrawerFill.header))
        .anatomyPart("drawer.header")
    }

    private func switcherHints(compact: Bool) -> some View {
        HStack(spacing: compact ? Spacing.sm : ListDrawerMetrics.headerGap) {
            ForEach(Array(state.hints.enumerated()), id: \.offset) { _, hint in
                SwitcherHeaderHintPill(key: hint.keys, label: hint.word, theme: theme)
                    .anatomyPart("drawer.hint", text: "\(hint.word) \(hint.keys)", font: .body)
                    .accessibilityLabel("\(hint.word) \(hint.keys)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func previewPanel(maxHeight: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                ForEach(state.previewLines) { line in
                    Text(attributedPreviewLine(line))
                        .font(Typography.font(.small, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.md)
            .textSelection(.enabled)
            .modernOverlayScrollbars()
        }
        .frame(maxHeight: maxHeight)
        .accessibilityLabel("Selected result preview")
    }

    private func attributedPreviewLine(_ line: PreviewLine) -> AttributedString {
        var text = AttributedString()
        for segment in line.segments {
            let color = segment.fgColor
            var span = AttributedString(segment.text)
            span.foregroundColor = Color(
                red: Double((color >> 16) & 255) / 255,
                green: Double((color >> 8) & 255) / 255,
                blue: Double(color & 255) / 255
            )
            if segment.bold {
                span.inlinePresentationIntent = .stronglyEmphasized
            }
            text.append(span)
        }
        return text
    }

    // MARK: - Search field

    @ViewBuilder
    private var searchField: some View {
        HStack(spacing: Spacing.md) {
            Text(pickerTitle)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .fixedSize()

            Rectangle()
                .fill(theme.roleColor(.border).opacity(0.28))
                .frame(width: Spacing.pixel, height: 14)

            if !state.modePrefix.isEmpty {
                modePrefixBadge
            }

            if state.listKeys {
                // Nothing to filter, so there is no query to type.
                Spacer(minLength: 0)
            } else {
                queryField
                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                    .anatomyPart("picker.query", text: state.query, font: .emphasis, monospaced: true, enabled: state.empty != nil)
            }

            if state.empty != nil {
                Text(state.hints.map { "\($0.keys) \($0.word)" }.joined(separator: "   "))
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .fixedSize()
                    .anatomyPart("picker.hints", text: "move run close", font: .body)
            }

            if state.totalCount > 0 && state.empty == nil {
                Text("\(state.filteredCount) / \(state.totalCount)")
                    .font(Typography.font(.small, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .fixedSize()
            }
        }
        .padding(.horizontal, Spacing.lg)
        .frame(height: 34)
        .background(theme.roleColor(.surfaceBar))
    }

    private var queryField: some View {
        PickerQueryField(
            authoritativeText: state.query,
            generation: state.queryGeneration,
            acknowledgedEditSequence: state.acknowledgedQueryEditSeq,
            placeholder: isDrawer ? "" : (state.placeholder.isEmpty ? "Filter…" : state.placeholder),
            placeholderColor: theme.roleColor(.textMuted),
            style: InlineEditFieldStyle(
                textColor: theme.roleColor(.text),
                selectionBackgroundColor: theme.roleColor(.focus).opacity(0.28),
                selectionForegroundColor: theme.roleColor(.text),
                insertionPointColor: theme.roleColor(.focus)
            ),
            binds: state.binds,
            sendAction: queryFieldAction,
            completionPending: state.awaitingQueryCompletion,
            awaitingCompletion: { state.awaitingQueryCompletion }
        )
    }

    @ViewBuilder
    private var modePrefixBadge: some View {
        Text("[\(state.modePrefix)]")
            .font(Typography.font(.body, design: .monospaced))
            .foregroundStyle(theme.accent)
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.hairline)
            .background(
                RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(theme.accent.opacity(0.14))
            )
            .accessibilityLabel(Text("Picker mode \(state.modePrefix)"))
    }

    // MARK: - Results list

    @ViewBuilder
    private func resultsList(maxListHeight: CGFloat, isNarrow: Bool) -> some View {
        VStack(spacing: 0) {
            if case .loading = state.loadStatus {
                HStack(spacing: Spacing.sm) {
                    ProgressView()
                        .controlSize(.small)
                    Text(state.title.isEmpty ? "Loading..." : "\(state.title)...")
                        .font(Typography.font(.emphasis))
                        .foregroundStyle(theme.popupFg.opacity(0.8))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .frame(minHeight: 48)
            } else if case .error(let message) = state.loadStatus {
                Text(message)
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.popupFg)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .frame(minHeight: 48)
            }

            let showsActiveColumn = state.items.contains(where: \.isActive)
            let showsAnnotationColumn = !isDrawer && state.items.contains(where: { !$0.annotation.isEmpty })
            let showsIconColumn = state.items.contains(where: \.hasLeadingIcon)
            let showsStatusColumn = !isDrawer && state.items.contains(where: \.hasStatus)
            let hasLineNumberRail = Self.hasLineNumberRail(state.items)
            let emptyLeadingInset = (isDrawer ? ListDrawerMetrics.sideInset : Spacing.lg) + (showsActiveColumn ? ListDrawerMetrics.iconWidth + Spacing.sm : 0)

            if let empty = state.empty {
                EmptyListHeader(empty: empty, textColor: theme.popupFg, mutedColor: theme.popupSecondaryFg)
                    .padding(.leading, emptyLeadingInset)
                    .padding(.trailing, isDrawer ? ListDrawerMetrics.sideInset : Spacing.lg)
                    .padding(.top, EmptyStateMetrics.inset)
                    .padding(.bottom, EmptyStateMetrics.whyToActions)
            }

            if case .ready = state.loadStatus, state.empty == nil, state.items.isEmpty && !state.query.isEmpty {
                Text(isDrawer ? "No matches. Change your query or press Escape to return." : "No matches")
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.popupFg.opacity(0.35))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .frame(maxHeight: maxListHeight)
                    .frame(minHeight: 48)
            } else if !state.items.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: isDrawer ? ListDrawerMetrics.rowGap : 0) {
                            ForEach(state.items) { item in
                                VStack(spacing: 0) {
                                    // A section header is presentation only: it is not a button, has no activation identity, and selection, scrolling and clicks address the item below it.
                                    if let header = Self.sectionHeader(state.items, at: item.id) {
                                        PickerSectionHeader(title: header, isDrawer: isDrawer)
                                            .anatomyPart("listRow.section", text: header, font: .small, enabled: isDrawer)
                                        if let notice = Self.groupNotice(for: header, in: state.groupNotices) {
                                            PickerGroupNoticeRow(notice: notice, isDrawer: isDrawer)
                                                .anatomyPart("picker.groupNotice", text: notice.message, font: .body, enabled: !isDrawer)
                                        }
                                    }
                                    if let subheader = Self.subgroupHeader(state.items, at: item.id) {
                                        PickerSubgroupHeader(title: subheader, isDrawer: isDrawer)
                                            .anatomyPart("listRow.section", text: subheader, font: .small, enabled: isDrawer)
                                    }
                                    Button {
                                        activate(item)
                                    } label: {
                                        pickerItemRow(
                                            item,
                                            showsActiveColumn: showsActiveColumn,
                                            showsAnnotationColumn: showsAnnotationColumn,
                                            showsIconColumn: showsIconColumn,
                                            showsStatusColumn: showsStatusColumn,
                                            hasLineNumberRail: hasLineNumberRail,
                                            isNarrow: isNarrow
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .focusable(false)
                                    .disabled(!item.activation.isAvailable)
                                    .overlay {
                                        pickerSecondaryClickOverlay(for: item)
                                    }
                                    .accessibilityIdentifier("picker-choice-\(item.activation.generation)-\(item.activation.activationID)")
                                    .accessibilityLabel(Text(item.displayLabel))
                                    .accessibilityValue(pickerItemAccessibilityValue(item))
                                    .accessibilityAddTraits(item.id == state.effectiveSelectedIndex ? .isSelected : [])
                                    .accessibilityFocused(
                                        $accessibilityFocus,
                                        equals: .item(item.activation.generation, item.activation.activationID)
                                    )
                                }
                            }
                        }
                        .modernOverlayScrollbars()
                    }
                    .frame(maxHeight: maxListHeight)
                    .onScrollGeometryChange(for: CGRect.self) { geometry in
                        geometry.visibleRect
                    } action: { _, viewport in
                        if isDrawer { drawerViewport = viewport }
                    }
                    .onChange(of: state.effectiveSelectedIndex, initial: isDrawer) { _, newIndex in
                        withAnimation(nil) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                    .onChange(of: state.items.count) { _, _ in
                        withAnimation(nil) {
                            proxy.scrollTo(state.effectiveSelectedIndex, anchor: .center)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(pickerTitle) choices")
        .accessibilityValue(resultsAccessibilityValue)
    }

    @ViewBuilder
    private func pickerItemRow(
        _ item: PickerItem,
        showsActiveColumn: Bool,
        showsAnnotationColumn: Bool,
        showsIconColumn: Bool,
        showsStatusColumn: Bool,
        hasLineNumberRail: Bool,
        isNarrow: Bool
    ) -> some View {
        let isSelected: Bool = item.id == state.effectiveSelectedIndex
        let effectiveLayout: Wire.PickerRowLayout = (isDrawer || state.empty != nil) ? .inline : state.rowLayout
        let showColumns = !isDrawer && state.empty == nil && item.hasColumns
        let rowHeight: CGFloat = isDrawer ? Self.drawerItemHeight : Self.rowHeight(item, rowLayout: effectiveLayout, showsColumns: showColumns)
        let isNextStep = state.empty != nil
        PickerItemRow(
            item: item,
            isSelected: isSelected,
            query: state.query,
            itemHeight: rowHeight,
            isNextStep: isNextStep,
            isDrawer: isDrawer,
            rowLayout: effectiveLayout,
            showsItemColumns: showColumns,
            isNarrow: isNarrow,
            showsActiveColumn: showsActiveColumn,
            showsAnnotationColumn: showsAnnotationColumn,
            showsIconColumn: showsIconColumn,
            showsStatusColumn: showsStatusColumn,
            hasLineNumberRail: hasLineNumberRail,
            usesMonospacedLabel: Self.usesMonospacedLabel(labelStyle: state.labelStyle, isNextStep: isNextStep, isDrawer: isDrawer)
        )
        .contentShape(Rectangle())
    }

    static func usesMonospacedLabel(labelStyle: Wire.PickerLabelStyle, isNextStep: Bool, isDrawer: Bool) -> Bool {
        if isNextStep || isDrawer { return false }
        return labelStyle == .monospaced
    }

    static func hasLineNumberRail(_ items: [PickerItem]) -> Bool {
        var sawAny = false
        for item in items {
            if item.description.isEmpty { continue }
            sawAny = true
            guard item.description.hasPrefix(":") else { return false }
            let digits = item.description.dropFirst()
            if digits.isEmpty || digits.count > 7 || !digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
                return false
            }
        }
        return sawAny
    }

    @ViewBuilder
    private func pickerSecondaryClickOverlay(for item: PickerItem) -> some View {
        SecondaryClick {
            guard item.activation.isAvailable else { return }
            sendAction?(.openActMenu(generation: item.activation.generation, activationID: item.activation.activationID))
        }
        .accessibilityHidden(true)
    }

    private var pickerTitle: String {
        state.title.isEmpty ? "Picker" : state.title
    }

    private var currentActivationGeneration: UInt32 {
        state.items.first?.activation.generation ?? 0
    }

    private var resultsAccessibilityValue: String {
        switch state.loadStatus {
        case .loading:
            return "Loading"
        case .error(let message):
            return "Error: \(message)"
        case .ready:
            return state.items.isEmpty ? "No choices" : "\(state.items.count) choices"
        }
    }

    /// The row's spoken label: the name, then its status, then its description.
    static func rowAccessibilityLabel(_ item: PickerItem) -> String {
        [item.displayLabel, item.hasStatus ? item.status : "", item.description]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    static func rowHeight(_ item: PickerItem) -> CGFloat {
        item.stacksDescription ? stackedItemHeight : itemHeight
    }

    static func rowHeight(_ item: PickerItem, rowLayout: Wire.PickerRowLayout, showsColumns: Bool = false) -> CGFloat {
        if showsColumns {
            return (!item.description.isEmpty || !item.annotation.isEmpty || item.hasStatus) ? stackedItemHeight : itemHeight
        }
        return rowLayout == .inline && item.stacksDescription ? stackedItemHeight : itemHeight
    }

    /// The group notice matching a rendered section header, or nil.
    static func groupNotice(for group: String, in notices: [Wire.PickerGroupNotice]) -> Wire.PickerGroupNotice? {
        notices.first { $0.group == group }
    }

    /// The subgroup to name in a sub-header above `items[index]`, or nil. A sub-header goes above an item whose subgroup is not empty and differs from the previous item's, or whose group changed.
    static func subgroupHeader(_ items: [PickerItem], at index: Int) -> String? {
        guard items.indices.contains(index) else { return nil }
        let item = items[index]
        if item.subgroup.isEmpty { return nil }
        if index > 0 && items[index - 1].group == item.group && items[index - 1].subgroup == item.subgroup { return nil }
        return item.subgroup
    }

    /// The height of the headers (and optional group notice) drawn above `items[index]`.
    static func headerHeight(_ items: [PickerItem], at index: Int, isDrawer: Bool = false, groupNotices: [Wire.PickerGroupNotice] = []) -> CGFloat {
        let h = isDrawer ? sectionHeaderHeight : popupSectionHeaderHeight
        let section = sectionHeader(items, at: index)
        let noticeH: CGFloat = section.flatMap { groupNotice(for: $0, in: groupNotices) } != nil ? groupNoticeHeight : 0
        return (section == nil ? 0 : h + noticeH)
            + (subgroupHeader(items, at: index) == nil ? 0 : h)
    }

    /// The group to name in a section header above `items[index]`, or nil. A header goes above an item whose group is not empty and differs from the previous item's.
    static func sectionHeader(_ items: [PickerItem], at index: Int) -> String? {
        guard index >= 0, index < items.count else { return nil }
        let group = items[index].group
        if group.isEmpty { return nil }
        if index > 0 && items[index - 1].group == group { return nil }
        return group
    }

    /// The fit to report for the open picker, or nil while it has no result rows to show.
    static func fit(_ state: PickerState, listHeight: CGFloat) -> Fit? {
        let layout: Wire.PickerRowLayout = state.empty != nil ? .inline : state.rowLayout
        let rows = visibleRowCount(state.items, listHeight: listHeight, selectedIndex: state.effectiveSelectedIndex, rowLayout: layout, groupNotices: state.groupNotices)
        guard state.visible, state.activationGeneration > 0, rows > 0 else { return nil }
        return Fit(generation: state.activationGeneration, rows: UInt16(clamping: rows))
    }

    /// The number of result rows that fit whole in a list `listHeight` tall.
    ///
    /// The list keeps the highlighted row centered, so the count grows outward from that row, below and above in turn. A row counts only when it fits together with the section header above it. The highlighted row always counts, so a page never moves zero rows.
    static func visibleRowCount(_ items: [PickerItem], listHeight: CGFloat, selectedIndex: Int, rowLayout: Wire.PickerRowLayout = .inline, groupNotices: [Wire.PickerGroupNotice] = []) -> Int {
        guard !items.isEmpty, listHeight > 0 else { return 0 }
        let selected = min(max(selectedIndex, 0), items.count - 1)
        // Half a point of slack keeps a list sized to exactly N rows from losing one to rounding.
        let budget = listHeight + 0.5
        var used = rowCost(items, at: selected, rowLayout: rowLayout, groupNotices: groupNotices)
        var count = 1
        var below = selected + 1
        var above = selected - 1
        var growBelow = below < items.count
        var growAbove = above >= 0

        while growBelow || growAbove {
            if growBelow {
                let cost = rowCost(items, at: below, rowLayout: rowLayout, groupNotices: groupNotices)
                if used + cost <= budget {
                    used += cost
                    count += 1
                    below += 1
                    growBelow = below < items.count
                } else {
                    growBelow = false
                }
            }
            if growAbove {
                let cost = rowCost(items, at: above, rowLayout: rowLayout, groupNotices: groupNotices)
                if used + cost <= budget {
                    used += cost
                    count += 1
                    above -= 1
                    growAbove = above >= 0
                } else {
                    growAbove = false
                }
            }
        }
        return count
    }

    /// The height one row takes in the list, with the section header drawn above it.
    private static func rowCost(_ items: [PickerItem], at index: Int, rowLayout: Wire.PickerRowLayout, groupNotices: [Wire.PickerGroupNotice]) -> CGFloat {
        rowHeight(items[index], rowLayout: rowLayout, showsColumns: items[index].hasColumns) + headerHeight(items, at: index, groupNotices: groupNotices)
    }

    /// The unclipped height of every row and section header, which bounds the scrolling list.
    static func listContentHeight(_ items: [PickerItem], rowLayout: Wire.PickerRowLayout = .inline, groupNotices: [Wire.PickerGroupNotice] = []) -> CGFloat {
        var height: CGFloat = 0
        for index in items.indices {
            height += rowHeight(items[index], rowLayout: rowLayout, showsColumns: items[index].hasColumns) + headerHeight(items, at: index, groupNotices: groupNotices)
        }
        return height
    }

    private func pickerItemAccessibilityValue(_ item: PickerItem) -> String {
        var values: [String] = []
        values.append(item.id == state.effectiveSelectedIndex ? "selected" : "available")
        if item.isActive {
            values.append("current")
        }
        if item.hasStatus {
            values.append(item.status)
        }
        if !item.activation.isAvailable {
            values.append("unavailable")
        }
        if let cols = item.columns {
            for value in [cols.primary, cols.secondary, cols.tertiary] where !value.isEmpty {
                values.append(value)
            }
        }
        if !item.description.isEmpty {
            values.append(item.description)
        }
        return values.joined(separator: ", ")
    }

    private func activate(_ item: PickerItem) {
        guard item.activation.isAvailable else { return }
        sendAction?(.activateItem(generation: item.activation.generation, activationID: item.activation.activationID))
    }

    private var queryFieldAction: ViewActionHandler<PickerQueryField.Action>? {
        guard let sendAction else { return nil }
        return { action in
            switch action {
            case .queryChanged(let generation, let editSequence, let text):
                state.noteQueryEdit(generation: generation, sequence: editSequence)
                sendAction(.queryChanged(generation: generation, editSequence: editSequence, text: text))
            case .keyPress(let codepoint, let modifiers):
                sendKey?(codepoint, modifiers)
            }
        }
    }

    private func updateAccessibilityFocus() {
        guard state.visible else {
            accessibilityFocus = nil
            return
        }
        guard let item = state.items.first(where: { $0.id == state.effectiveSelectedIndex }),
              item.activation.isAvailable else {
            accessibilityFocus = nil
            return
        }
        accessibilityFocus = .item(item.activation.generation, item.activation.activationID)
    }

}

/// Reserve editable query space before compressing the header's labels. Hints
/// and the spacer use only surplus width; full-size labels and gaps stay
/// unchanged whenever they fit alongside a usable query.
private struct SwitcherHeaderLayout: Layout {
    let headerHeight: CGFloat
    let preferredInset: CGFloat
    let preferredGap: CGFloat
    let compactGap: CGFloat

    private let queryReservation: CGFloat = 80
    // Room for several monospaced characters in the native scrolling field.
    private let minimumQueryWidth: CGFloat = 40

    static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .horizontal
        return properties
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let allocation = columns(proposal: proposal, subviews: subviews)
        return CGSize(width: allocation.width, height: headerHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let proposal = ProposedViewSize(width: bounds.width, height: bounds.height)
        let allocation = columns(proposal: proposal, subviews: subviews)
        var x = bounds.minX + allocation.inset
        for (subview, width) in zip(subviews, allocation.widths) {
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + allocation.gap
        }
    }

    private func columns(proposal: ProposedViewSize, subviews: Subviews) -> (width: CGFloat, widths: [CGFloat], inset: CGFloat, gap: CGFloat) {
        let intrinsic = ProposedViewSize(width: nil, height: proposal.height)
        var widths = subviews.map { subview in
            subview[SwitcherHeaderPart.self] == .fixed ? subview.sizeThatFits(intrinsic).width : 0
        }
        let labelWidth = widths.reduce(0, +)
        let query = subviews.firstIndex { $0[SwitcherHeaderPart.self] == .query }
        let hints = subviews.firstIndex { $0[SwitcherHeaderPart.self] == .hints }
        let preferred = query == nil ? 0 : queryReservation
        let idealHints = hints.map { subviews[$0].sizeThatFits(intrinsic).width } ?? 0
        let gapCount = CGFloat(max(0, subviews.count - 1))
        let ideal = labelWidth + preferred + idealHints + 2 * preferredInset + gapCount * preferredGap
        let offered = max(0, proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal)
        let queryFloor = min(query == nil ? 0 : minimumQueryWidth, offered)
        let inset = min(preferredInset, (offered - queryFloor) / 2)
        let innerWidth = max(0, offered - 2 * inset)
        let labelAndGapBudget = max(0, innerWidth - queryFloor)
        let gap = if labelWidth + gapCount * preferredGap <= labelAndGapBudget {
            preferredGap
        } else {
            min(compactGap, labelAndGapBudget / max(1, gapCount))
        }
        let columnBudget = max(0, innerWidth - gapCount * gap)
        let labelBudget = max(0, columnBudget - queryFloor)
        if labelWidth > labelBudget {
            // Give shorter labels their ideal widths first, then share the rest
            // among longer ones. A long title or prefix cannot starve the count.
            let labels = subviews.indices.filter { subviews[$0][SwitcherHeaderPart.self] == .fixed }
                .sorted { widths[$0] < widths[$1] }
            var remaining = labelBudget
            for (offset, index) in labels.enumerated() {
                let width = min(widths[index], remaining / CGFloat(labels.count - offset))
                widths[index] = width
                remaining -= width
            }
        }
        let available = max(0, columnBudget - widths.reduce(0, +))
        let reserved = min(preferred, available)

        let hintBudget = min(idealHints, available - reserved)
        if let hints, hintBudget > 0 {
            widths[hints] = min(hintBudget, subviews[hints].sizeThatFits(
                ProposedViewSize(width: hintBudget, height: proposal.height)
            ).width)
        }
        let remaining = available - (hints.map { widths[$0] } ?? 0)
        if let query {
            widths[query] = max(reserved, remaining / 2)
        }
        if let spacer = subviews.firstIndex(where: { $0[SwitcherHeaderPart.self] == .spacer }) {
            widths[spacer] = remaining - (query.map { widths[$0] } ?? 0)
        }
        return (offered, widths, inset, gap)
    }
}

private nonisolated enum SwitcherHeaderPart: LayoutValueKey, Equatable, Sendable {
    case fixed, query, spacer, hints

    static let defaultValue = SwitcherHeaderPart.fixed
}

private enum PickerAccessibilityFocus: Hashable {
    case item(UInt32, UInt32)
}

/// Plain inline shortcut button for Switcher drawer header hints.
private struct SwitcherHeaderHintPill: View {
    let key: String
    let label: String
    let theme: ThemeColors

    var body: some View {
        HStack(spacing: Spacing.md) {
            Text(label)
                .font(Typography.font(.body))
                .foregroundStyle(theme.popupFg)
                .lineLimit(1)
            Text(key)
                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.accent)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, ListDrawerMetrics.pillSide)
        .frame(height: ListDrawerMetrics.pillHeight)
        .background(theme.popupFg.opacity(ListDrawerFill.chip), in: RoundedRectangle(cornerRadius: Radius.md))
        .contentShape(RoundedRectangle(cornerRadius: Radius.md))
    }
}

// MARK: - Section header

/// A non-selectable row that names the group of the items below it.
private struct PickerSectionHeader: View {
    let title: String
    let isDrawer: Bool

    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: Spacing.md) {
            Text(title)
                .font(Typography.font(.small, weight: .semibold))
                .tracking(isDrawer ? 0 : 0.8)
                .textCase(isDrawer ? nil : .uppercase)
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize()
            if !isDrawer {
                Rectangle()
                    .fill(theme.roleColor(.border).opacity(0.28))
                    .frame(height: Spacing.pixel)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, isDrawer ? ListDrawerMetrics.sideInset : Spacing.lg)
        .padding(.top, isDrawer ? Spacing.sm : Spacing.md)
        .padding(.bottom, Spacing.xs)
        .frame(height: isDrawer ? PickerOverlay.sectionHeaderHeight : PickerOverlay.popupSectionHeaderHeight, alignment: isDrawer ? .bottomLeading : .center)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A non-selectable notice drawn once directly under a group header when filtering keeps at least one item in that group.
private struct PickerGroupNoticeRow: View {
    let notice: Wire.PickerGroupNotice
    let isDrawer: Bool

    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: Spacing.md) {
            if notice.hasStatus {
                let tone = statusColor(notice.statusTone)
                Text(notice.status)
                    .font(Typography.font(.small, weight: .medium))
                    .foregroundStyle(tone)
                    .lineLimit(1)
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, Spacing.hairline)
                    .background(Capsule().fill(tone.opacity(0.14)))
                    .fixedSize()
            }
            Text(notice.message)
                .font(Typography.font(.body))
                .foregroundStyle(theme.roleColor(.textMuted))
                .lineLimit(2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, isDrawer ? ListDrawerMetrics.sideInset : Spacing.lg)
        .padding(.vertical, Spacing.xs)
        .frame(minHeight: PickerOverlay.groupNoticeHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func statusColor(_ tone: Wire.PickerStatusTone) -> Color {
        switch tone {
        case .ready: return theme.gitAddedFg
        case .warn: return theme.gutterWarningFg
        case .error: return theme.gutterErrorFg
        case .checking, .neutral, .absent: return theme.popupMutedFg
        }
    }
}

/// A non-selectable row that names a sub-section inside the section above it, such as one Minga task's files under Changed. It is quieter than a section header: regular weight and indented.
private struct PickerSubgroupHeader: View {
    let title: String
    let isDrawer: Bool

    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Text(title)
                .font(Typography.font(.small))
                .foregroundStyle(theme.popupMutedFg)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.leading, (isDrawer ? ListDrawerMetrics.sideInset : Spacing.lg) + Spacing.lg)
        .padding(.trailing, isDrawer ? ListDrawerMetrics.sideInset : Spacing.lg)
        .padding(.top, Spacing.xs)
        .padding(.bottom, Spacing.xs)
        .frame(height: isDrawer ? PickerOverlay.sectionHeaderHeight : PickerOverlay.popupSectionHeaderHeight, alignment: .bottomLeading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Picker item row (separate View for observation isolation)

private struct PickerItemRow: View {
    let item: PickerItem
    let isSelected: Bool
    let query: String
    let itemHeight: CGFloat
    let isNextStep: Bool
    let isDrawer: Bool
    let rowLayout: Wire.PickerRowLayout
    let showsItemColumns: Bool
    let isNarrow: Bool
    let showsActiveColumn: Bool
    let showsAnnotationColumn: Bool
    let showsIconColumn: Bool
    let showsStatusColumn: Bool
    let hasLineNumberRail: Bool
    let usesMonospacedLabel: Bool

    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: rowLayout == .inline && !showsItemColumns ? Spacing.sm : Spacing.lg) {
            if showsActiveColumn {
                leadingSlot
            }
            itemIcon
            if showsItemColumns, let cols = item.columns {
                itemColumnsContent(cols)
            } else {
                switch rowLayout {
                case .inline:
                    if item.stacksDescription && !isDrawer {
                        VStack(alignment: .leading, spacing: Spacing.hairline) {
                            HStack(spacing: Spacing.sm) {
                                highlightedLabel
                                Spacer(minLength: Spacing.xs)
                                itemAnnotation
                                statusChip
                            }
                            highlightedDescription
                        }
                    } else {
                        highlightedLabel

                        if !item.description.isEmpty {
                            highlightedDescription
                        }

                        Spacer(minLength: Spacing.xs)
                        if showsAnnotationColumn || !item.annotation.isEmpty {
                            itemAnnotation
                                .frame(width: showsAnnotationColumn && !isDrawer ? 74 : nil, alignment: .leading)
                        }
                        statusChip
                    }
                case .alignedRail:
                    alignedRailContent
                case .alignedValueRail:
                    alignedValueRailContent
                }
            }
        }
        .padding(.horizontal, isDrawer ? ListDrawerMetrics.sideInset : Spacing.lg)
        .frame(height: itemHeight)
        .background(selectionBackground)
        .overlay(alignment: .leading) {
            if isSelected && !isNextStep {
                Rectangle()
                    .fill(theme.roleColor(.focus))
                    .frame(width: ListDrawerMetrics.selectionEdgeWidth)
                    .anatomyPart("listRow.selection", enabled: isDrawer && isSelected)
                    .allowsHitTesting(false)
            } else if isNextStep && isSelected {
                RoundedRectangle(cornerRadius: Radius.accent)
                    .fill(theme.roleColor(.focus))
                    .frame(width: ListDrawerMetrics.selectionEdgeWidth, height: itemHeight - Spacing.xs)
                    .anatomyPart("emptyState.selectionEdge", enabled: isNextStep)
                    .padding(.leading, Spacing.xs)
            }
        }
        .id(item.id)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(PickerOverlay.rowAccessibilityLabel(item)))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: - Subviews

    /// The leading slot distinguishes the current value from the selection.
    private var leadingSlot: some View {
        Group {
            if item.isActive {
                Image(systemName: "circle.fill")
                    .font(Typography.font(.symbol))
                    .foregroundStyle(theme.accent)
            } else {
                Color.clear
            }
        }
        .frame(width: 14)
        .accessibilityHidden(true)
    }

    /// The BEAM's status text in a tinted chip. The text always carries the meaning; the tone only colors it.
    @ViewBuilder
    private var statusChip: some View {
        if item.hasStatus {
            let tone = statusToneColor(item.statusTone)
            Text(item.status)
                .font(Typography.font(.body).monospacedDigit())
                .foregroundStyle(tone)
                .lineLimit(1)
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, Spacing.hairline)
                .background(
                    Capsule()
                        .fill(tone.opacity(0.12))
                )
                .fixedSize()
                .layoutPriority(1)
        }
    }

    private func statusToneColor(_ tone: Wire.PickerStatusTone) -> Color {
        switch tone {
        case .ready: return theme.gitAddedFg
        case .warn: return theme.gutterWarningFg
        case .error: return theme.gutterErrorFg
        case .checking, .neutral, .absent: return theme.popupMutedFg
        }
    }

    @ViewBuilder
    private func itemColumnsContent(_ cols: Wire.PickerItemColumns) -> some View {
        let hasSecondLine = !item.description.isEmpty || !item.annotation.isEmpty || item.hasStatus
        let primaryWidth: CGFloat = isNarrow ? 124 : 146
        let secondaryWidth: CGFloat = isNarrow ? 62 : 70
        let tertiaryWidth: CGFloat = isNarrow ? 106 : 128

        VStack(alignment: .leading, spacing: Spacing.hairline) {
            HStack(spacing: isNarrow ? Spacing.md : Spacing.lg) {
                highlightedLabel
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)

                if !isNarrow {
                    columnCell(cols.primary, width: primaryWidth, color: isSelected ? theme.roleColor(.text) : theme.roleColor(.textMuted), tabular: true)
                }
                columnCell(cols.secondary, width: secondaryWidth, color: isSelected ? theme.roleColor(.text) : theme.roleColor(.textMuted), tabular: true)
                columnCell(cols.tertiary, width: tertiaryWidth, color: isSelected ? theme.roleColor(.text) : theme.roleColor(.textMuted), tabular: false)
            }

            if hasSecondLine {
                HStack(spacing: Spacing.sm) {
                    if !item.description.isEmpty {
                        highlightedDescription
                    } else {
                        Spacer(minLength: 0)
                    }
                    if !item.description.isEmpty {
                        Spacer(minLength: Spacing.xs)
                    }
                    if !item.annotation.isEmpty {
                        itemAnnotation
                    }
                    statusChip
                }
            }
        }
    }

    @ViewBuilder
    private func columnCell(_ text: String, width: CGFloat, color: Color, tabular: Bool) -> some View {
        let baseFont = Typography.font(.body, design: tabular ? .monospaced : .default)
        let font = tabular ? baseFont.monospacedDigit() : baseFont
        if text.isEmpty {
            Color.clear
                .frame(width: width, height: 1)
                .accessibilityHidden(true)
        } else {
            Text(text)
                .font(font)
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: width, alignment: .leading)
        }
    }

    @ViewBuilder
    private var alignedRailContent: some View {
        if showsActiveColumn {
            highlightedLabel
                .frame(width: isNarrow ? 165 : 190, alignment: .leading)

            railTextCell(
                monospaced: usesMonospacedLabel,
                color: isSelected ? theme.roleColor(.text) : theme.roleColor(.textMuted),
                truncation: usesMonospacedLabel ? .head : .tail,
                tabular: false
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if usesMonospacedLabel && hasLineNumberRail {
            highlightedLabel
                .frame(maxWidth: .infinity, alignment: .leading)

            railTextCell(
                monospaced: true,
                color: isSelected ? theme.roleColor(.text) : theme.roleColor(.textMuted),
                truncation: .tail,
                tabular: true
            )
            .frame(width: 60, alignment: .trailing)
        } else {
            highlightedLabel
                .frame(maxWidth: .infinity, alignment: .leading)

            railTextCell(
                monospaced: true,
                color: isSelected ? theme.roleColor(.text) : theme.roleColor(.textMuted),
                truncation: usesMonospacedLabel ? .head : .tail,
                tabular: usesMonospacedLabel
            )
            .frame(width: usesMonospacedLabel ? (isNarrow ? 180 : 220) : (isNarrow ? 165 : 185), alignment: .leading)
        }

        if showsAnnotationColumn {
            itemAnnotation
                .frame(width: 74, alignment: .leading)
        }

        if showsStatusColumn {
            if showsActiveColumn {
                statusChip
            } else if item.hasStatus {
                statusChip
                    .frame(width: 68, alignment: .trailing)
            } else {
                Color.clear
                    .frame(width: 68, height: 1)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private var alignedValueRailContent: some View {
        highlightedLabel
            .frame(width: isNarrow ? 128 : 148, alignment: .leading)

        railTextCell(
            monospaced: true,
            color: theme.roleColor(.info),
            truncation: .tail,
            tabular: true
        )
        .frame(width: isNarrow ? 120 : 144, alignment: .leading)

        proseAnnotationCell
            .frame(maxWidth: .infinity, alignment: .leading)

        if showsStatusColumn {
            if item.hasStatus {
                statusChip
                    .frame(minWidth: 68, alignment: .trailing)
            } else {
                Color.clear
                    .frame(width: 68, height: 1)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private var itemIcon: some View {
        if item.hasLeadingIcon {
            Text(item.icon)
                .font(.custom("Symbols Nerd Font Mono", size: Typography.Step.emphasis.rawValue))
                .foregroundStyle(iconColor(item.iconColor))
                .frame(width: 18, alignment: .center)
        } else if showsIconColumn {
            Color.clear
                .frame(width: 18, height: 1)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func railTextCell(monospaced: Bool, color: Color, truncation: Text.TruncationMode, tabular: Bool) -> some View {
        let desc = item.description
        let descPositions = TextHighlighting.fuzzyMatchPositions(desc, query: query)
        let design: Font.Design = monospaced ? .monospaced : .default
        let baseFont = Typography.font(.body, design: design)
        let matchFont = Typography.font(.body, weight: .semibold, design: design)
        let font = tabular ? baseFont.monospacedDigit() : baseFont

        if descPositions.isEmpty {
            Text(desc)
                .font(font)
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(truncation)
        } else {
            Text(TextHighlighting.attributedString(
                desc,
                matchPositions: descPositions,
                baseFont: font,
                matchFont: tabular ? matchFont.monospacedDigit() : matchFont,
                baseColor: color,
                matchColor: theme.roleColor(.focus)
            ))
            .lineLimit(1)
            .truncationMode(truncation)
        }
    }

    @ViewBuilder
    private var proseAnnotationCell: some View {
        let text = item.annotation
        let fg = isSelected ? theme.roleColor(.text) : theme.roleColor(.textMuted)
        let matchPositions = TextHighlighting.fuzzyMatchPositions(text, query: query)

        if text.isEmpty {
            Color.clear
                .frame(height: 1)
                .accessibilityHidden(true)
        } else if matchPositions.isEmpty {
            Text(text)
                .font(Typography.font(.body))
                .foregroundStyle(fg)
                .lineLimit(1)
                .truncationMode(.tail)
        } else {
            Text(TextHighlighting.attributedString(
                text,
                matchPositions: matchPositions,
                baseFont: Typography.font(.body),
                matchFont: Typography.font(.body, weight: .semibold),
                baseColor: fg,
                matchColor: theme.roleColor(.focus)
            ))
            .lineLimit(1)
            .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var itemAnnotation: some View {
        if !item.annotation.isEmpty {
            if isNextStep || isDrawer {
                Text(item.annotation)
                    .font(isNextStep ? Typography.monospacedSmall : Typography.font(.small, design: .monospaced))
                    .foregroundStyle(isNextStep ? theme.roleColor(.text) : theme.roleColor(.textMuted))
                    .anatomyPart("picker.stepAnnotation", text: item.annotation, font: .small, monospaced: true, enabled: isNextStep)
                    .fixedSize(horizontal: isNextStep, vertical: false)
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, Spacing.hairline)
                    .background {
                        if !isNextStep {
                            RoundedRectangle(cornerRadius: Radius.sm)
                                .fill(theme.roleColor(.text).opacity(ListDrawerFill.chip))
                        }
                    }
                    .layoutPriority(item.hasStatus || isNextStep ? 1 : 0)
            } else {
                Text(item.annotation)
                    .font(Typography.font(.small, weight: isSelected ? .semibold : .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(theme.roleColor(.focus))
                    .lineLimit(1)
                    .layoutPriority(item.hasStatus ? 1 : 0)
            }
        } else {
            Color.clear
                .frame(height: 1)
                .accessibilityHidden(true)
        }
    }

    // MARK: - Match highlighting

    @ViewBuilder
    private var highlightedLabel: some View {
        let label = item.displayLabel
        let matchSet = item.displayMatchPositions
        let fg = theme.roleColor(.text)
        let design: Font.Design = usesMonospacedLabel ? .monospaced : .default
        let font = Typography.font(.emphasis, weight: isSelected && !isDrawer && !isNextStep ? .medium : .regular, design: design)

        Group {
            if isNextStep || matchSet.isEmpty {
                Text(label)
                    .font(font)
                    .foregroundStyle(fg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .anatomyPart("picker.stepLabel", text: label, font: .emphasis, monospaced: usesMonospacedLabel, enabled: isNextStep)
            } else {
                Text(TextHighlighting.attributedString(
                    label,
                    matchPositions: matchSet,
                    baseFont: font,
                    matchFont: Typography.font(.emphasis, weight: .semibold, design: design),
                    baseColor: fg,
                    matchColor: theme.roleColor(.focus)
                ))
                .lineLimit(1)
                .truncationMode(.tail)
            }
        }
        .anatomyPart("listRow.title", text: label, font: .emphasis, enabled: isDrawer)
    }

    @ViewBuilder
    private var highlightedDescription: some View {
        let desc = item.description
        let descPositions = TextHighlighting.fuzzyMatchPositions(desc, query: query)
        let fg = isSelected ? theme.roleColor(.text) : theme.roleColor(.textMuted)

        Group {
            if descPositions.isEmpty {
                Text(desc)
                    .font(Typography.font(.body))
                    .foregroundStyle(fg)
                    .lineLimit(1)
                    .truncationMode(descriptionTruncation)
            } else {
                Text(TextHighlighting.attributedString(
                    desc,
                    matchPositions: descPositions,
                    baseFont: Typography.font(.body),
                    matchFont: Typography.font(.body, weight: .semibold),
                    baseColor: fg,
                    matchColor: theme.roleColor(.focus)
                ))
                .lineLimit(1)
                .truncationMode(descriptionTruncation)
            }
        }
        .anatomyPart("listRow.meta", text: desc, font: .body, enabled: isDrawer)
    }

    /// Paths keep their end (the file name). A row with a status chip keeps the start of its description (the route and account).
    private var descriptionTruncation: Text.TruncationMode {
        item.hasStatus ? .tail : .head
    }

    // MARK: - Helpers

    @ViewBuilder
    private var selectionBackground: some View {
        if isDrawer {
            ZStack {
                Rectangle().fill(theme.roleColor(.text).opacity(ListDrawerFill.row))
                if isSelected {
                    Rectangle().fill(theme.roleColor(.focus).opacity(0.12))
                }
            }
        } else if isSelected {
            Rectangle()
                .fill(theme.roleColor(.focus).opacity(0.12))
        } else {
            Color.clear
        }
    }

    private func iconColor(_ rgb: UInt32) -> Color {
        if rgb == 0 { return theme.popupFg.opacity(0.5) }
        return Color(
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }
}

private func pickerPreviewState() -> PickerState {
    let state = PickerState()
    state.update(
        visible: true,
        selectedIndex: 1,
        filteredCount: 5,
        totalCount: 42,
        title: "Find File",
        query: "edit",
        hasPreview: false,
        rawItems: [
            Wire.PickerItem(iconColor: 0x98BE65, flags: 0, label: "\u{f0e7}editor.ex", description: "lib/minga/editor.ex", annotation: "", matchPositions: [1, 2, 3, 4]),
            Wire.PickerItem(iconColor: 0x98BE65, flags: 0, label: "\u{f0e7}editor_test.exs", description: "test/minga/editor_test.exs", annotation: "test", matchPositions: [1, 2, 3, 4]),
            Wire.PickerItem(iconColor: 0x51AFEF, flags: 0, label: "\u{f0e7}EditorNSView.swift", description: "macos/Sources/EditorNSView.swift", annotation: "swift", matchPositions: [1, 2, 3, 4]),
            Wire.PickerItem(iconColor: 0xECBE7B, flags: 0, label: "\u{f085}edit_mode.ex", description: "lib/minga/mode/edit_mode.ex", annotation: "", matchPositions: [1, 2, 3, 4]),
            Wire.PickerItem(iconColor: 0xC678DD, flags: 0, label: "\u{f0e7}editor_config.ex", description: "lib/minga/editor/config.ex", annotation: "", matchPositions: [1, 2, 3, 4]),
        ],
        modePrefix: "",
        labelStyle: .monospaced
    )
    return state
}

#Preview("Picker") {
    let theme = PreviewFixtures.theme()
    ZStack(alignment: .top) {
        theme.editorBg
        PickerOverlay(state: pickerPreviewState(), sendAction: { _ in })
    }
    .frame(width: 700, height: 500)
    .clipped()
    .environment(\.themeColors, theme)
}
