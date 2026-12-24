/// The which-key panel (docs/design/surfaces.md, docs/design/anatomy.md "Which-key panel").
///
/// One edge-to-edge docked tray anchored flush above the modeline with a 16 pt internal horizontal inset
/// matching `StatusBarView.sideInset`, so its edges stay fixed across every prefix. A 40 pt tinted header
/// band holds clickable 24 pt capsule breadcrumb pills and live counts on the left and 24 pt capsule key
/// pills on the right. Entries render as 26 pt full-row soft pills (8 pt corners, 6 pt vertical gap, 10 pt
/// inner horizontal padding) holding a 13 pt BEAM-authored semantic icon, 13 pt label (with a 9 pt SF Symbol
/// chevron for groups), optional live count or plain ⌘ badge, and a trailing bold monospaced accent key.
/// Fades in within 120 ms, and not at all under Reduce Motion.
///
/// Every row and every parent breadcrumb chip is a button (docs/design/surfaces.md, Mouse): a row presses its
/// key, a crumb goes back up to it. Each click names the panel's path, so the BEAM ignores one aimed at a panel
/// that has moved on.

import AppKit
import SwiftUI
import MingaProtocol

/// Measurements for the docked which-key tray (docs/design/anatomy.md, "Which-key panel").
public enum WhichKeyMetrics {
    /// 40 pt: the tinted header band (matching drawer headers).
    public static let headerHeight: CGFloat = 40
    /// 24 pt: capsule pills (`⌫ back`, `esc close`, and breadcrumb chips) in the header.
    public static let pillHeight: CGFloat = 24
    /// 26 pt: minimum row pill height per entry.
    public static let rowPitch: CGFloat = 26
    /// 6 pt: vertical spacing between row pills inside a column (32 pt pitch).
    public static let rowSpacing: CGFloat = Spacing.sm
    /// 10 pt: horizontal padding inside each full-row pill.
    public static let rowInsetH: CGFloat = Spacing.md + Spacing.hairline
    /// 18 pt: aligned slot width for BEAM-authored 12 pt SF Symbol icons.
    public static let iconWidth: CGFloat = 18
    /// 16 pt: internal horizontal inset inside the edge-to-edge docked panel (`StatusBarView.sideInset`).
    public static let sideInset: CGFloat = Spacing.xl
    /// 8 pt: gap between icon, label, and trailing elements inside each row pill.
    public static let iconToLabelGap: CGFloat = Spacing.md
    /// 11 pt: horizontal padding inside header capsule pills (`ListDrawerMetrics.pillSide`).
    public static let pillSidePadding: CGFloat = Spacing.lg - Spacing.pixel
    /// 6 pt: diameter of the needs-you status dot beside live counts.
    public static let statusDotSize: CGFloat = 6
    /// 10 pt: diameter of the needs-you status dot halo.
    public static let statusHaloSize: CGFloat = 10
    /// 185 pt: minimum column width before reducing columns per band.
    public static let minColumnWidth: CGFloat = 185
    /// 12 rows: fallback maximum rows per column when single-column or overflowing.
    public static let maxRowsPerColumn = 12
}

/// Maps BEAM-authored semantic icon names (`WhichKeyEntry.icon`) to SF Symbols.
enum WhichKeyIcon {
    static func symbol(for name: String) -> String? {
        switch name {
        case "agent": return "sparkles"
        case "search": return "magnifyingglass"
        case "code": return "chevron.left.forwardslash.chevron.right"
        case "git": return "arrow.triangle.branch"
        case "file": return "doc"
        case "buffers": return "square.stack"
        case "windows": return "macwindow"
        case "open": return "sidebar.left"
        case "help": return "questionmark.circle"
        case "toggles": return "switch.2"
        case "quit": return "power"
        case "terminal": return "terminal"
        case "list": return "list.bullet"
        case "check": return "checkmark.circle"
        case "stop": return "stop.circle"
        case "edit": return "pencil"
        case "queue": return "tray.full"
        case "pin": return "pin"
        case "save": return "square.and.arrow.down"
        case "trash": return "trash"
        case "copy": return "doc.on.doc"
        case "spark": return "wand.and.stars"
        case "next": return "arrow.right"
        case "prev": return "arrow.left"
        default: return nil
        }
    }
}

public struct WhichKeyOverlay: View {
    public enum Action: Equatable, Sendable {
        case press(path: String, codepoint: UInt32, modifiers: UInt8)
        case back(path: String)
    }

    public init(state: WhichKeyState, sendAction: ViewActionHandler<Action>? = nil) {
        self.state = state
        self.sendAction = sendAction
    }

    public let state: WhichKeyState
    public let sendAction: ViewActionHandler<Action>?
    @Environment(\.themeColors) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    /// Minimum entry row pitch (28 pt).
    static let rowPitch: CGFloat = WhichKeyMetrics.rowPitch
    /// A section taller than this splits into further columns when overflowing vertically.
    static let maxRowsPerColumn = WhichKeyMetrics.maxRowsPerColumn
    /// The fade-in budget from surfaces.md.
    public static let fadeDuration: Double = 0.12

    /// The panel's fade-in: within 120 ms, and none under Reduce Motion (AC 5).
    public static func fadeAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: fadeDuration)
    }

    private var isLightTheme: Bool {
        let rgb = theme.sentRoleColorRGB(.surface) ?? 0
        let r = Int((rgb >> 16) & 0xFF)
        let g = Int((rgb >> 8) & 0xFF)
        let b = Int(rgb & 0xFF)
        return (r * 299 + g * 587 + b * 114) > 128_000
    }

    public var body: some View {
        if state.visible && !state.entries.isEmpty {
            // The window offers the overlay its available region, not the other way round. A long command must never become a minimum width of the shell.
            GeometryReader { geometry in
                let panelWidth = geometry.size.width
                let contentWidth = max(0, panelWidth - 2 * WhichKeyMetrics.sideInset)
                WhichKeyPlacement(available: geometry.size, panelWidth: panelWidth) {
                    panel(panelWidth: panelWidth, contentWidth: contentWidth)
                }
            }
            .transition(.opacity.animation(Self.fadeAnimation(reduceMotion: reduceMotion)))
        }
    }

    private func panel(panelWidth: CGFloat, contentWidth: CGFloat) -> some View {
        let panelShape = UnevenRoundedRectangle(
            topLeadingRadius: Radius.lg,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: Radius.lg
        )
        return VStack(alignment: .leading, spacing: 0) {
            header.fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .vertical) {
                columns(contentWidth: contentWidth)
                    .padding(.horizontal, WhichKeyMetrics.sideInset)
                    .padding(.top, Spacing.lg)
                    .padding(.bottom, WhichKeyMetrics.sideInset)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView(.vertical) {
                    columns(contentWidth: contentWidth)
                        .padding(.horizontal, WhichKeyMetrics.sideInset)
                        .padding(.top, Spacing.lg)
                        .padding(.bottom, WhichKeyMetrics.sideInset)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modernOverlayScrollbars()
                }
                .id(state.path)
            }
        }
        .frame(width: panelWidth, alignment: .leading)
        .background(theme.roleColor(.surfaceRaised))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.roleColor(.border).opacity(0.65))
                .frame(height: Spacing.pixel)
        }
        .clipShape(panelShape)
        .anatomyPart("whichKey.panel")
        .shadow(radius: 14, x: 0, y: -4)
    }

    // MARK: - Header

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Spacing.md) {
                breadcrumb
                Spacer(minLength: Spacing.xl)
                hints
            }
            .frame(minHeight: WhichKeyMetrics.headerHeight)

            // Keep the breadcrumb and key pills on separate lines when a narrow test window cannot fit both.
            VStack(alignment: .leading, spacing: Spacing.xs) {
                breadcrumb
                hints
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.vertical, Spacing.sm)
        }
        .padding(.horizontal, WhichKeyMetrics.sideInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isLightTheme ? theme.editorBg.opacity(0.55) : theme.roleColor(.surfaceBar))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.roleColor(.border).opacity(0.40))
                .frame(height: Spacing.pixel)
        }
    }

    var hints: some View {
        HStack(alignment: .center, spacing: Spacing.md) {
            ForEach(Array(state.hints.enumerated()), id: \.offset) { _, hint in
                hintButton(hint)
            }
        }
    }

    @ViewBuilder
    private func hintButton(_ hint: Wire.WhichKeyHint) -> some View {
        let offered = state.model
        let pill = HStack(alignment: .center, spacing: Spacing.md) {
            Text(hint.label)
                .font(Typography.font(.body))
                .foregroundStyle(theme.roleColor(.textMuted))
            hintKey(hint.key)
        }
        .padding(.horizontal, WhichKeyMetrics.pillSidePadding)
        .frame(height: WhichKeyMetrics.pillHeight)
        .background(
            RoundedRectangle(cornerRadius: Radius.md)
                .fill(isLightTheme ? theme.editorBg.opacity(0.80) : theme.editorFg.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .strokeBorder(
                    isLightTheme ? theme.roleColor(.border).opacity(0.45) : theme.editorFg.opacity(0.16),
                    lineWidth: Spacing.pixel
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        .fixedSize(horizontal: true, vertical: false)
        .anatomyPart("whichKey.hint", text: "\(hint.label) \(hint.key)", font: .body)

        if let action = hintAction(for: hint.key, offered: offered) {
            Button(action: {
                guard state.model == offered else { return }
                sendAction?(action)
            }) { pill }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .accessibilityLabel("\(hint.key) \(hint.label)")
        } else {
            pill
        }
    }

    private func hintAction(for key: String, offered: Wire.WhichKey) -> Action? {
        switch key {
        case "⌫":
            if let parent = offered.breadcrumb.dropLast().last {
                return .back(path: parent.path)
            }
            return .press(path: offered.path, codepoint: 127, modifiers: 0)
        case "esc":
            return .press(path: offered.path, codepoint: 27, modifiers: 0)
        default:
            return nil
        }
    }

    /// The colour role a count's tone names: the needs-you and failure state roles, as the modeline draws the same facts, or the secondary colour for a plain count.
    private func countColor(_ tone: Wire.WhichKeyCountTone) -> Color {
        switch tone {
        case .needsYou: theme.roleColor(.needsYou)
        case .error: theme.roleColor(.failure)
        case .muted: theme.roleColor(.textMuted)
        }
    }

    /// A hint's key. Backspace draws as the SF Symbol, because ⌫ in the monospaced face reads as a close control.
    @ViewBuilder
    private func hintKey(_ key: String) -> some View {
        if key == "⌫" {
            Image(systemName: "delete.left")
                .font(Typography.font(.small, weight: .semibold))
                .foregroundStyle(theme.roleColor(.focus))
                .accessibilityLabel("Backspace")
        } else {
            Text(key)
                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.roleColor(.focus))
        }
    }

    private var breadcrumbText: String {
        state.breadcrumb.map { $0.label.isEmpty ? $0.key : "\($0.key) \($0.label)" }.joined(separator: " › ")
    }

    var breadcrumb: some View {
        HStack(alignment: .center, spacing: Spacing.xs) {
            ForEach(Array(state.breadcrumb.enumerated()), id: \.offset) { index, crumb in
                if index > 0 {
                    Text("›")
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.roleColor(.textMuted))
                }
                crumbButton(crumb)
            }
            if !state.count.isEmpty {
                countLabel(state.count, tone: state.countTone)
                    .padding(.leading, Spacing.xs)
            }
        }
        .lineLimit(1)
        .anatomyPart("whichKey.breadcrumb", text: breadcrumbText, font: .emphasis)
    }

    /// A crumb above the open group is a clickable chip that goes back up to it; the open group's own chip is static.
    @ViewBuilder
    private func crumbButton(_ crumb: Wire.WhichKeyCrumb) -> some View {
        let offered = state.model
        let isCurrent = crumb.path == state.path
        let chip = HStack(alignment: .center, spacing: Spacing.xs) {
            Text(crumb.key)
                .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.roleColor(.focus))
            if !crumb.label.isEmpty {
                Text(crumb.label)
                    .font(Typography.font(.emphasis, weight: .semibold))
                    .foregroundStyle(theme.popupFg)
            }
        }
        .padding(.horizontal, Spacing.md)
        .frame(height: WhichKeyMetrics.pillHeight)
        .background(
            RoundedRectangle(cornerRadius: Radius.md)
                .fill(
                    isCurrent
                        ? theme.roleColor(.focus).opacity(ListDrawerFill.tint)
                        : (isLightTheme ? theme.editorBg.opacity(0.80) : theme.editorFg.opacity(0.09))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.md)
                .strokeBorder(
                    isCurrent
                        ? theme.roleColor(.focus).opacity(0.28)
                        : (isLightTheme ? theme.roleColor(.border).opacity(0.45) : theme.editorFg.opacity(0.16)),
                    lineWidth: Spacing.pixel
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: Radius.md))

        if isCurrent {
            chip
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(crumb.label.isEmpty ? crumb.key : "\(crumb.key) \(crumb.label)")
                .help(crumb.label.isEmpty ? crumb.key : "\(crumb.key) \(crumb.label)")
        } else {
            Button(action: {
                guard state.model == offered else { return }
                sendAction?(.back(path: crumb.path))
            }) { chip }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("Back to \(crumb.path)")
                .accessibilityLabel("Back to \(crumb.label.isEmpty ? crumb.key : crumb.label)")
        }
    }

    // MARK: - Columns

    private func columns(contentWidth: CGFloat) -> some View {
        let colsPerBand = max(1, WhichKeyLayout.columnsPerBand(for: state.sections, availableWidth: contentWidth))
        let built = WhichKeyLayout.columns(
            state.sections,
            maxRows: Self.maxRowsPerColumn,
            columnCount: colsPerBand,
            displayScale: displayScale
        )
        let bands = stride(from: 0, to: built.count, by: colsPerBand).map {
            Array(built[$0..<min($0 + colsPerBand, built.count)])
        }
        return VStack(alignment: .leading, spacing: Spacing.md) {
            ForEach(Array(bands.enumerated()), id: \.offset) { _, band in
                WhichKeyColumnGrid(
                    columnsPerBand: colsPerBand,
                    columnGap: Spacing.panel,
                    bandGap: Spacing.md,
                    minColumnWidth: WhichKeyMetrics.minColumnWidth
                ) {
                    ForEach(band) { column in
                        columnView(column)
                    }
                }
                .background {
                    if band.count > 1 {
                        GeometryReader { geo in
                            let colWidth = max(0, (geo.size.width - CGFloat(colsPerBand - 1) * Spacing.panel) / CGFloat(colsPerBand))
                            ForEach(0..<(band.count - 1), id: \.self) { index in
                                let x = CGFloat(index + 1) * colWidth + CGFloat(index) * Spacing.panel + (Spacing.panel - Spacing.pixel) / 2
                                Rectangle()
                                    .fill(theme.roleColor(.border).opacity(0.20))
                                    .frame(width: Spacing.pixel, height: geo.size.height)
                                    .position(x: x + Spacing.pixel / 2, y: geo.size.height / 2)
                            }
                        }
                    }
                }
            }
        }
    }

    func columnView(_ column: WhichKeyLayout.Column) -> some View {
        VStack(alignment: .leading, spacing: WhichKeyMetrics.rowSpacing) {
            if column.hasHeading {
                Text(column.title)
                    .font(Typography.font(.small, weight: .semibold))
                    .textCase(.uppercase)
                    .tracking(0.6)
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .anatomyPart("whichKey.groupName", text: column.title, font: .small)
                    .padding(.bottom, Spacing.sm)
            }
            ForEach(Array(column.entries.enumerated()), id: \.offset) { _, entry in
                entryRow(entry, showIconSlot: column.hasIcons)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .anatomyPart("whichKey.column")
    }

    private func entryRow(_ entry: Wire.WhichKeyEntry, showIconSlot: Bool) -> some View {
        let offered = state.model
        return WhichKeyRowButton(isLightTheme: isLightTheme, action: {
            guard state.model == offered else { return }
            sendAction?(.press(path: offered.path, codepoint: entry.codepoint, modifiers: entry.modifiers))
        }) {
            HStack(alignment: .center, spacing: WhichKeyMetrics.iconToLabelGap) {
                if showIconSlot {
                    entryIcon(entry)
                }
                entryLabel(entry)
                Spacer(minLength: 0)
                if !entry.count.isEmpty {
                    countLabel(entry.count, tone: entry.countTone, anatomyPartName: "whichKey.entryCount")
                }
                if !entry.platformKey.isEmpty {
                    platformBadge(entry.platformKey)
                }
                entryKey(entry.key)
            }
            .padding(.horizontal, WhichKeyMetrics.rowInsetH)
            .frame(minHeight: Self.rowPitch)
        }
        .help("\(entry.key) \(entry.label) \(entry.count)")
        .accessibilityLabel("\(entry.key) \(entry.label) \(entry.count)")
        .accessibilityHint("Press \(entry.key)")
        .anatomyPart("whichKey.entry", text: "\(entry.key) \(entry.label)")
    }

    @ViewBuilder
    private func entryLabel(_ entry: Wire.WhichKeyEntry) -> some View {
        let displayTitle = Self.displayLabel(for: entry)
        if entry.isGroup {
            HStack(alignment: .center, spacing: Spacing.xs) {
                Text(displayTitle)
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.popupFg)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .anatomyPart("whichKey.entryLabel", text: displayTitle, font: .emphasis)
                Image(systemName: "chevron.right")
                    .font(Typography.font(.micro, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.group))
                    .accessibilityHidden(true)
            }
            .layoutPriority(1)
        } else {
            Text(displayTitle)
                .font(Typography.font(.emphasis))
                .foregroundStyle(theme.popupFg)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
                .anatomyPart("whichKey.entryLabel", text: displayTitle, font: .emphasis)
        }
    }

    private static func displayLabel(for entry: Wire.WhichKeyEntry) -> String {
        guard entry.isGroup else { return entry.label }
        if entry.label.hasSuffix(" ›") {
            return String(entry.label.dropLast(2))
        }
        if entry.label.hasSuffix("›") {
            return String(entry.label.dropLast(1))
        }
        return entry.label
    }

    private static func displayCount(_ count: String, tone: Wire.WhichKeyCountTone) -> String {
        guard tone == .needsYou else { return count }
        return count.drop(while: { $0 == "·" || $0.isWhitespace }).trimmingCharacters(in: .whitespaces)
    }

    @ViewBuilder
    private func countLabel(_ count: String, tone: Wire.WhichKeyCountTone, anatomyPartName: String? = nil) -> some View {
        let text = Self.displayCount(count, tone: tone)
        let countText = Text(text)
            .font(Typography.font(.body, weight: tone == .needsYou ? .medium : .regular))
            .foregroundStyle(countColor(tone))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)

        if tone == .needsYou {
            HStack(alignment: .center, spacing: Spacing.xs) {
                ZStack {
                    Circle()
                        .fill(theme.roleColor(.needsYou).opacity(0.25))
                        .frame(width: WhichKeyMetrics.statusHaloSize, height: WhichKeyMetrics.statusHaloSize)
                    Circle()
                        .fill(theme.roleColor(.needsYou))
                        .frame(width: WhichKeyMetrics.statusDotSize, height: WhichKeyMetrics.statusDotSize)
                }
                .accessibilityHidden(true)
                if let partName = anatomyPartName {
                    countText.anatomyPart(partName, text: text, font: .body)
                } else {
                    countText
                }
            }
        } else if let partName = anatomyPartName {
            countText.anatomyPart(partName, text: text, font: .body)
        } else {
            countText
        }
    }

    private func entryKey(_ key: String) -> some View {
        Text(key)
            .font(Typography.font(.small, weight: .semibold, design: .monospaced))
            .foregroundStyle(theme.roleColor(.focus))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .anatomyPart("whichKey.entryKey", text: key)
    }

    @ViewBuilder
    private func entryIcon(_ entry: Wire.WhichKeyEntry) -> some View {
        if let symbol = WhichKeyIcon.symbol(for: entry.icon) {
            Image(systemName: symbol)
                .font(Typography.font(.body, weight: .regular))
                .foregroundStyle(iconColor(for: entry))
                .frame(width: WhichKeyMetrics.iconWidth, height: 14, alignment: .center)
                .accessibilityHidden(true)
                .anatomyPart("whichKey.entryIcon")
        } else {
            Color.clear
                .frame(width: WhichKeyMetrics.iconWidth, height: 14)
        }
    }

    private func iconColor(for entry: Wire.WhichKeyEntry) -> Color {
        if entry.countTone == .needsYou {
            return theme.roleColor(.needsYou)
        }
        return entry.isGroup ? theme.roleColor(.group) : theme.roleColor(.textMuted)
    }

    private func platformBadge(_ key: String) -> some View {
        Text(key)
            .font(Typography.font(.small, weight: .medium, design: .monospaced))
            .foregroundStyle(theme.roleColor(.textMuted))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .anatomyPart("whichKey.platformKey", text: key, font: .small, monospaced: true)
    }
}

/// A which-key row as a full-row soft pill button: resting fill and 1 pt hairline border at rest,
/// tinted accent fill on hover so the row a click will press is unmistakable.
private struct WhichKeyRowButton<Label: View>: View {
    let isLightTheme: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(\.themeColors) private var theme
    @State private var hovered = false

    var body: some View {
        let restingFill = isLightTheme ? theme.editorBg.opacity(0.55) : theme.editorFg.opacity(0.055)
        let hoverFill = theme.roleColor(.focus).opacity(isLightTheme ? 0.10 : 0.14)
        let borderColor = isLightTheme ? theme.roleColor(.text).opacity(0.10) : theme.editorFg.opacity(0.10)

        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: Radius.lg)
                        .fill(hovered ? hoverFill : restingFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.lg)
                        .strokeBorder(borderColor, lineWidth: Spacing.pixel)
                )
                .contentShape(RoundedRectangle(cornerRadius: Radius.lg))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .pointingHandCursor()
    }
}

/// Anchors the full-width docked tray at the bottom of the available region without affecting sibling views.
private struct WhichKeyPlacement: Layout {
    let available: CGSize
    let panelWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        available
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let panel = subviews.first else { return }
        let width = min(panelWidth, bounds.width)
        panel.place(at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom,
                    proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}

/// Places columns into an even horizontal grid of `columnsPerBand` columns per band, wrapping onto
/// further bands when more columns exist than fit across the tray.
private struct WhichKeyColumnGrid: Layout {
    let columnsPerBand: Int
    let columnGap: CGFloat
    let bandGap: CGFloat
    let minColumnWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrangement(width: bounds.width, subviews: subviews).frames
        for (column, frame) in zip(subviews, frames) {
            column.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                         anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrangement(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        guard !subviews.isEmpty else { return (.zero, []) }
        let perBand = max(columnsPerBand, 1)
        let effectiveWidth = width.isFinite ? width : CGFloat(perBand) * minColumnWidth + CGFloat(perBand - 1) * columnGap
        let colWidth = max(0, (effectiveWidth - CGFloat(perBand - 1) * columnGap) / CGFloat(perBand))

        var frames: [CGRect] = []
        var y: CGFloat = 0
        var start = 0
        while start < subviews.count {
            let end = min(start + perBand, subviews.count)
            let band = subviews[start..<end]
            var bandHeight: CGFloat = 0
            for column in band {
                let h = column.sizeThatFits(ProposedViewSize(width: colWidth, height: nil)).height
                bandHeight = max(bandHeight, h)
            }
            for (index, _) in band.enumerated() {
                let x = CGFloat(index) * (colWidth + columnGap)
                frames.append(CGRect(x: x, y: y, width: colWidth, height: bandHeight))
            }
            y += bandHeight
            if end < subviews.count { y += bandGap }
            start = end
        }
        return (CGSize(width: effectiveWidth, height: y), frames)
    }
}

/// Column layout for the which-key panel: multi-section panels keep each named section in its own column
/// (splitting tall sections by `maxRows`), while single unnamed submenus distribute evenly across columns
/// so small groups like `SPC f` or `SPC q` fill the docked tray cleanly.
public enum WhichKeyLayout {
    public struct Column: Identifiable, Equatable {
        public let id: Int
        public let title: String
        public let hasHeading: Bool
        public let hasIcons: Bool
        public let entries: [Wire.WhichKeyEntry]
    }

    /// How many grid columns fit side by side in `availableWidth` for `sections`.
    public static func columnsPerBand(for sections: [WhichKeySection], availableWidth: CGFloat) -> Int {
        guard availableWidth.isFinite, availableWidth > 0 else { return 1 }
        let slot = WhichKeyMetrics.minColumnWidth + Spacing.panel
        let byWidth = max(1, Int(((availableWidth + Spacing.panel) / slot).rounded(.down)))
        if sections.count > 1 {
            return min(byWidth, sections.count)
        }
        let count = sections.first?.entries.count ?? 1
        return min(byWidth, 4, max(count, 1))
    }

    public static func columns(
        _ sections: [WhichKeySection],
        maxRows: Int,
        columnCount: Int = 1,
        displayScale: CGFloat = 2
    ) -> [Column] {
        _ = displayScale
        let titled = sections.contains { !$0.title.isEmpty }
        let hasIcons = sections.contains { section in
            section.entries.contains { WhichKeyIcon.symbol(for: $0.icon) != nil }
        }
        let rows = max(maxRows, 1)

        // Single unnamed section (e.g. `SPC f`, `SPC q`, `SPC a q`, `SPC b`): distribute evenly across columns.
        if sections.count == 1, let only = sections.first, only.title.isEmpty, columnCount > 1, only.entries.count > 1 {
            let cols = min(columnCount, only.entries.count)
            let neededRows = (only.entries.count + cols - 1) / cols
            if neededRows <= rows {
                return balancedColumns(
                    only.entries,
                    columnCount: cols,
                    hasHeading: titled,
                    hasIcons: hasIcons
                )
            }
        }

        var columns: [Column] = []
        for section in sections {
            var start = 0
            while start < section.entries.count {
                let chunk = Array(section.entries[start..<min(start + rows, section.entries.count)])
                columns.append(Column(
                    id: columns.count,
                    title: start == 0 ? section.title : "",
                    hasHeading: titled,
                    hasIcons: hasIcons,
                    entries: chunk
                ))
                start += rows
            }
        }
        return columns
    }

    private static func balancedColumns(
        _ entries: [Wire.WhichKeyEntry],
        columnCount: Int,
        hasHeading: Bool,
        hasIcons: Bool
    ) -> [Column] {
        let base = entries.count / columnCount
        let remainder = entries.count % columnCount
        var columns: [Column] = []
        var offset = 0
        for index in 0..<columnCount {
            let size = base + (index < remainder ? 1 : 0)
            let chunk = Array(entries[offset..<(offset + size)])
            offset += size
            columns.append(Column(
                id: index,
                title: "",
                hasHeading: hasHeading,
                hasIcons: hasIcons,
                entries: chunk
            ))
        }
        return columns
    }
}

#Preview("Which Key") {
    let theme = PreviewFixtures.theme()
    let entries: [Wire.WhichKeyEntry] = [
        .init(kind: 0, key: "l", label: "Agents", section: "Agents", count: "· 1 \(SpineState.needsYou.word.lowercased())", countTone: .needsYou, icon: "list"),
        .init(kind: 0, key: "t", label: "New background agent", section: "Agents", icon: "spark"),
        .init(kind: 0, key: "i", label: "Inspect subagent", section: "Agents", icon: "search"),
        .init(kind: 0, key: "s", label: "Stop", section: "Agents", platformKey: "⌘.", icon: "stop"),
        .init(kind: 0, key: "n", label: "New agent", section: "Agent", icon: "spark"),
        .init(kind: 0, key: "v", label: "Agent split", section: "Agent", icon: "windows"),
        .init(kind: 0, key: "?", label: "Ask about this", section: "Agent", icon: "help"),
        .init(kind: 0, key: "e", label: "Rewrite selection", section: "Agent", icon: "edit"),
        .init(kind: 1, key: "q", label: "Queue ›", section: "Agent", icon: "queue"),
        .init(kind: 0, key: "r", label: "Review agent changes", section: "Changes", count: "· 2", icon: "check"),
        .init(kind: 0, key: "y", label: "Keep Minga change", section: "Changes", icon: "check"),
        .init(kind: 0, key: "d", label: "Reject Minga change", section: "Changes", icon: "trash"),
        .init(kind: 0, key: "u", label: "Reject all…", section: "Changes", icon: "trash"),
        .init(kind: 1, key: "x", label: "Context ›", section: "More", icon: "copy"),
        .init(kind: 1, key: "S", label: "Agent ›", section: "More", icon: "agent"),
        .init(kind: 0, key: "W", label: "Why this line", section: "More", icon: "agent"),
        .init(kind: 0, key: "A", label: "Code autobiography", section: "More", icon: "agent"),
    ]
    let model = Wire.WhichKey(
        visible: true, path: "SPC a",
        breadcrumb: [.init(key: "SPC", path: "SPC"), .init(key: "a", label: "Agent", path: "SPC a")],
        count: "· 1 \(SpineState.needsYou.word.lowercased())", countTone: .needsYou,
        hints: [.init(key: "⌫", label: "back"), .init(key: "esc", label: "close")],
        entries: entries)
    return WhichKeyOverlay(state: WhichKeyState(model: model))
        .frame(width: 1200, height: 320)
        .background(theme.editorBg)
        .environment(theme)
}
