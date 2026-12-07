/// The which-key panel (docs/design/surfaces.md, docs/design/anatomy.md "Which-key panel").
///
/// One panel anchored above the modeline: the breadcrumb and the panel's own keys, then the sections the BEAM sends, each as wide as its longest entry when there is room. Columns wrap into bands before labels truncate.
/// Rows sit on the 24 pt row pitch; keys sit in a fixed key column (the column's widest key plus `md`) in the accent colour. Group names and plain counts use the secondary colour. ⌘ keys use the panel foreground so the small symbols stay legible.
/// A needs-you or error count draws in that state's role, as the modeline does. Fades in within 120 ms, and not at all under Reduce Motion.
///
/// Every row and every breadcrumb crumb is a button (docs/design/surfaces.md, Mouse): a row presses its key, a crumb
/// goes back up to it. Each click names the panel's path, so the BEAM ignores one aimed at a panel that has moved on.

import AppKit
import SwiftUI
import MingaProtocol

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

    /// anatomy.md row pitch: every clickable row is 24 pt.
    static let rowPitch: CGFloat = 24
    /// A section taller than this splits into further columns, so the panel stays well inside the window.
    static let maxRowsPerColumn = 12
    /// The fade-in budget from surfaces.md.
    public static let fadeDuration: Double = 0.12

    /// The panel's fade-in: within 120 ms, and none under Reduce Motion (AC 5).
    public static func fadeAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: fadeDuration)
    }

    public var body: some View {
        if state.visible && !state.entries.isEmpty {
            // The window offers the overlay its available region, not the other way round. A long command must never become a minimum width of the shell.
            GeometryReader { geometry in
                WhichKeyPlacement(available: geometry.size) { panel }
            }
            .transition(.opacity.animation(Self.fadeAnimation(reduceMotion: reduceMotion)))
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .vertical) {
                columns.fixedSize(horizontal: false, vertical: true)
                ScrollView(.vertical) {
                    columns
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(state.path)
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md)
        .background(
            RoundedRectangle(cornerRadius: Radius.lg)
                .fill(theme.roleColor(.surfaceRaised))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.lg)
                .strokeBorder(theme.roleColor(.border), lineWidth: Spacing.pixel)
        )
        .anatomyPart("whichKey.panel")
    }

    // MARK: - Header

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
                breadcrumb
                Spacer(minLength: Spacing.xl)
                hints
            }
            .frame(height: Self.rowPitch)

            // Keep the title and close/back keys on separate lines when they cannot share a row.
            VStack(alignment: .leading, spacing: 0) {
                breadcrumb.frame(height: Self.rowPitch)
                hints.frame(height: Self.rowPitch)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    var hints: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xl) {
            ForEach(Array(state.hints.enumerated()), id: \.offset) { _, hint in
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    hintKey(hint.key)
                    Text(hint.label)
                        .font(Typography.font(.caption))
                        .foregroundStyle(theme.roleColor(.textMuted))
                }
                .fixedSize(horizontal: true, vertical: false)
                .anatomyPart("whichKey.hint", text: "\(hint.key) \(hint.label)", font: .caption)
            }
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
                .font(Typography.font(.caption))
                .foregroundStyle(theme.roleColor(.focus))
                .accessibilityLabel("Backspace")
        } else {
            Text(key)
                .font(Typography.monospacedSmall)
                .foregroundStyle(theme.roleColor(.focus))
        }
    }

    private var breadcrumbText: String {
        state.breadcrumb.map { $0.label.isEmpty ? $0.key : "\($0.key) \($0.label)" }.joined(separator: " › ")
    }

    var breadcrumb: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            ForEach(Array(state.breadcrumb.enumerated()), id: \.offset) { index, crumb in
                if index > 0 {
                    Text("›")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                }
                crumbButton(crumb)
            }
            if !state.count.isEmpty {
                Text(state.count)
                    .font(Typography.font(.caption))
                    .foregroundStyle(countColor(state.countTone))
            }
        }
        .lineLimit(1)
        .anatomyPart("whichKey.breadcrumb", text: breadcrumbText, font: .small)
    }

    /// A crumb above the open group goes back up to it; the open group's own crumb is plain text.
    @ViewBuilder
    private func crumbButton(_ crumb: Wire.WhichKeyCrumb) -> some View {
        let offered = state.model
        let words = HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            Text(crumb.key)
                .font(Typography.monospacedSmall)
                .foregroundStyle(theme.roleColor(.focus))
            if !crumb.label.isEmpty {
                Text(crumb.label)
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.popupFg)
            }
        }
        if crumb.path == state.path {
            words.accessibilityElement(children: .ignore)
                .accessibilityLabel(crumb.label.isEmpty ? crumb.key : "\(crumb.key) \(crumb.label)")
                .help(crumb.label.isEmpty ? crumb.key : "\(crumb.key) \(crumb.label)")
        } else {
            Button(action: {
                guard state.model == offered else { return }
                sendAction?(.back(path: crumb.path))
            }) { words }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("Back to \(crumb.path)")
                .accessibilityLabel("Back to \(crumb.label.isEmpty ? crumb.key : crumb.label)")
        }
    }

    // MARK: - Columns

    private var columns: some View {
        WhichKeyColumnFlow(columnGap: Spacing.panel, bandGap: Spacing.md) {
            ForEach(WhichKeyLayout.columns(state.sections, maxRows: Self.maxRowsPerColumn, displayScale: displayScale)) { column in
                columnView(column)
            }
        }
    }

    func columnView(_ column: WhichKeyLayout.Column) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if column.hasHeading {
                Text(column.title)
                    .font(Typography.font(.caption, weight: .semibold))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .anatomyPart("whichKey.groupName", text: column.title, font: .caption)
                    .padding(.bottom, Spacing.xs)
            }
            ForEach(Array(column.entries.enumerated()), id: \.offset) { _, entry in
                entryRow(entry, keyWidth: column.keyWidth)
            }
        }
        // A row fills its column, but the column accepts the width of its band.
        .anatomyPart("whichKey.column")
    }

    private func entryRow(_ entry: Wire.WhichKeyEntry, keyWidth: CGFloat) -> some View {
        let offered = state.model
        return WhichKeyRowButton(action: {
            guard state.model == offered else { return }
            sendAction?(.press(path: offered.path, codepoint: entry.codepoint, modifiers: entry.modifiers))
        }) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(entry.key)
                    .fixedSize(horizontal: true, vertical: false)
                    .font(Typography.monospacedSmall)
                    .foregroundStyle(theme.roleColor(.focus))
                    .anatomyPart("whichKey.entryKey", text: entry.key, font: .small, monospaced: true)
                    .frame(width: keyWidth, alignment: .leading)
                HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
                    // Group rows arrive from the BEAM as Title Case labels with a trailing chevron ("Session ›") and
                    // draw in the group colour role (docs/design/keys.md); commands are plain text.
                    Text(entry.label)
                        .font(Typography.font(.body))
                        .foregroundStyle(entry.isGroup ? theme.roleColor(.group) : theme.popupFg)
                        .lineLimit(1)
                        .truncationMode(entry.isGroup ? .middle : .tail)
                        .layoutPriority(1)
                        .anatomyPart("whichKey.entryLabel", text: entry.label, font: .body)
                    if !entry.count.isEmpty {
                        Text(entry.count)
                            .font(Typography.font(.caption))
                            .foregroundStyle(countColor(entry.countTone))
                            .lineLimit(1)
                            .anatomyPart("whichKey.entryCount", text: entry.count, font: .caption)
                    }
                    if !entry.platformKey.isEmpty {
                        Text(entry.platformKey)
                            .fixedSize(horizontal: true, vertical: false)
                            .font(Typography.font(.body, weight: .bold, design: .monospaced))
                            .lineLimit(1)
                            .foregroundStyle(theme.popupFg)
                            .anatomyPart("whichKey.platformKey", text: entry.platformKey, font: .body, monospaced: true)
                    }
                }
            }
        }
        // Key, label, count and ⌘ key share one baseline (anatomy rule 3), not one vertical centre.
        .frame(height: Self.rowPitch)
        .help("\(entry.key) \(entry.label) \(entry.count)")
        .accessibilityLabel("\(entry.key) \(entry.label) \(entry.count)")
        .accessibilityHint("Press \(entry.key)")
        .anatomyPart("whichKey.entry", text: "\(entry.key) \(entry.label)")
    }
}

/// A which-key row as a plain button: the whole row is the target, and a hover tints it so the row a click will
/// press is the one under the pointer.
private struct WhichKeyRowButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(\.themeColors) private var theme
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(hovered ? theme.popupSelBg : Color.clear)
                .padding(.horizontal, -Spacing.xs)
        )
        .onHover { hovered = $0 }
        .pointingHandCursor()
    }
}

/// The region is allocated by the window. Measure the panel's preferred width, cap it to that region, and anchor the fitted panel at the bottom without affecting sibling views.
private struct WhichKeyPlacement: Layout {
    let available: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        available
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let panel = subviews.first else { return }
        let width = min(panel.sizeThatFits(.unspecified).width, bounds.width)
        panel.place(at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom,
                    proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}

/// Pack whole columns in semantic order. Only a column wider than the available band needs compression; never offer its ideal width back to the window as a minimum.
private struct WhichKeyColumnFlow: Layout {
    let columnGap: CGFloat
    let bandGap: CGFloat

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
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var bandHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for column in subviews {
            let ideal = column.sizeThatFits(.unspecified)
            let columnWidth = min(ideal.width, width)
            let height = column.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height
            if x > 0 && x + columnGap + columnWidth > width {
                y += bandHeight + bandGap
                x = 0
                bandHeight = 0
            }
            if x > 0 { x += columnGap }
            frames.append(CGRect(x: x, y: y, width: columnWidth, height: height))
            x += columnWidth
            usedWidth = max(usedWidth, x)
            bandHeight = max(bandHeight, height)
        }
        return (CGSize(width: usedWidth, height: y + bandHeight), frames)
    }
}

/// Column layout for the which-key panel: each section becomes one column, split top to bottom into more columns
/// when it is taller than the row budget. Each column's key slot is its widest key plus `md`, so every label in the
/// column starts at the same edge (anatomy.md rule 2).
public enum WhichKeyLayout {
    public struct Column: Identifiable, Equatable {
        public let id: Int
        public let title: String
        public let hasHeading: Bool
        public let entries: [Wire.WhichKeyEntry]
        public let keyWidth: CGFloat
    }

    public static func columns(_ sections: [WhichKeySection], maxRows: Int, displayScale: CGFloat) -> [Column] {
        let titled = sections.contains { !$0.title.isEmpty }
        let font = NSFont.monospacedSystemFont(ofSize: Typography.Step.small.rawValue, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let rows = max(maxRows, 1)
        var columns: [Column] = []
        for section in sections {
            var start = 0
            while start < section.entries.count {
                let chunk = Array(section.entries[start..<min(start + rows, section.entries.count)])
                let widest = chunk.reduce(CGFloat.zero) { width, entry in
                    max(width, (entry.key as NSString).size(withAttributes: attributes).width)
                }
                // Match SwiftUI Text's backing-pixel fit before adding the key-to-label gap.
                let keyWidth = (widest * displayScale).rounded(.up) / displayScale
                columns.append(Column(
                    id: columns.count,
                    title: start == 0 ? section.title : "",
                    hasHeading: titled,
                    entries: chunk,
                    keyWidth: keyWidth + Spacing.md
                ))
                start += rows
            }
        }
        return columns
    }
}

#Preview("Which Key") {
    let theme = PreviewFixtures.theme()
    let entries: [Wire.WhichKeyEntry] = [
        .init(kind: 0, key: "a", label: "Tasks", section: "Tasks", count: "· 1 \(SpineState.needsYou.word.lowercased())", countTone: .needsYou),
        .init(kind: 0, key: "t", label: "New task", section: "Tasks"),
        .init(kind: 0, key: "i", label: "Inspect subagent", section: "Tasks"),
        .init(kind: 0, key: "s", label: "Stop", section: "Tasks", platformKey: "⌘."),
        .init(kind: 0, key: "n", label: "New conversation", section: "Conversation"),
        .init(kind: 0, key: "v", label: "Conversation split", section: "Conversation"),
        .init(kind: 0, key: "?", label: "Ask about this", section: "Conversation"),
        .init(kind: 0, key: "e", label: "Rewrite selection", section: "Conversation"),
        .init(kind: 1, key: "q", label: "Queue ›", section: "Conversation"),
        .init(kind: 0, key: "r", label: "Review task changes", section: "Changes", count: "· 2"),
        .init(kind: 0, key: "y", label: "Keep Minga change", section: "Changes"),
        .init(kind: 0, key: "d", label: "Reject Minga change", section: "Changes"),
        .init(kind: 0, key: "u", label: "Reject all…", section: "Changes"),
        .init(kind: 1, key: "x", label: "Context ›", section: "More"),
        .init(kind: 1, key: "S", label: "Session ›", section: "More"),
        .init(kind: 0, key: "W", label: "Why this line", section: "More"),
        .init(kind: 0, key: "A", label: "Code autobiography", section: "More"),
    ]
    let model = Wire.WhichKey(
        visible: true, path: "SPC a",
        breadcrumb: [.init(key: "SPC", path: "SPC"), .init(key: "a", label: "Agent", path: "SPC a")],
        count: "· 1 \(SpineState.needsYou.word.lowercased())", countTone: .needsYou,
        hints: [.init(key: "⌫", label: "back"), .init(key: "esc", label: "close")],
        entries: entries)
    return WhichKeyOverlay(state: WhichKeyState(model: model))
        .frame(width: 900, height: 320)
        .background(theme.editorBg)
        .environment(theme)
}
