import MingaProtocol
import SwiftUI

/// One scroll region for the queue, independent of the transcript and composer.
struct AgentQueueView: View {
    let queue: Wire.AgentQueue
    let maximumHeight: CGFloat
    let sendAction: ViewActionHandler<AgentQueueRequest>?

    @Environment(\.themeColors) private var theme
    @State private var contentHeight: CGFloat?

    /// Every row shows the lines the BEAM sends (at most four, line breaks kept); this bounds a removed row to one.
    private static let removedPreviewLines = 1

    private var accent: Color { theme.agentInputBorder }
    private var selectedID: UInt64? {
        queue.focused && maximumHeight > 0 ? queue.selectedRow?.id : nil
    }
    /// Show the status header when focused, empty, or when removed entries exist; keep unfocused queues quiet above the composer.
    private var showsHeader: Bool {
        queue.focused || !queue.removed.isEmpty || queue.empty != nil || queue.pending.isEmpty
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: Spacing.xs) {
                    if showsHeader {
                        header
                    }
                    if let empty = queue.empty {
                        EmptyListPanel(
                            empty: empty, textColor: theme.agentTextFg, accentColor: accent,
                            selectionColor: accent.opacity(0.12), mutedColor: theme.agentMutedFg
                        ) { action in
                            if let request = queue.request(forEmptyAction: action) { sendAction?(request) }
                        }
                        .disabled(sendAction == nil)
                    }
                    ForEach(queue.pending) { row in
                        pendingRow(row)
                            .id(row.id)
                    }
                    if !queue.removedNote.isEmpty {
                        Text(queue.removedNote)
                            .font(Typography.font(.small))
                            .foregroundStyle(theme.agentSecondaryFg)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Spacing.lg)
                            .padding(.top, Spacing.xs)
                            .anatomyPart("queue.removedNote", text: queue.removedNote, font: .small)
                    }
                    ForEach(queue.removed) { row in
                        removedRow(row)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.xs)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
                contentHeight = height
            }
            .onChange(of: selectedID, initial: true) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
        .frame(height: min(maximumHeight, contentHeight ?? maximumHeight))
        .background(theme.agentCodeBg)
        .clipShape(.rect(cornerRadius: Radius.lg))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.lg)
                .strokeBorder(queue.focused ? accent.opacity(0.55) : theme.agentCodeBorder.opacity(0.35))
                .allowsHitTesting(false)
        }
        .background { Color.clear.anatomyPart("conversation.queue").accessibilityHidden(true).allowsHitTesting(false) }
        .padding(.horizontal, Spacing.xl)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(queue.title))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.md) {
                    titleAndSummary
                    if !queue.hints.isEmpty {
                        Spacer(minLength: Spacing.md)
                        HStack(spacing: Spacing.md) { hints }
                    }
                }
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    titleAndSummary
                    if !queue.hints.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Spacing.md) { hints }
                            VStack(alignment: .leading, spacing: Spacing.xs) { hints }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.top, Spacing.xs)
        .padding(.bottom, Spacing.xs)
    }

    private var titleAndSummary: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            Text(queue.title)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(theme.agentTextFg)
                .anatomyPart("queue.title", text: queue.title, font: .body)
            Text(queue.summary)
                .font(Typography.font(.body))
                .foregroundStyle(theme.agentMutedFg)
                .anatomyPart("queue.summary", text: queue.summary, font: .body)
        }
    }

    private var hints: some View {
        ForEach(queue.hints.indices, id: \.self) { index in
            let hint = queue.hints[index]
            let request = queue.request(for: hint.action)
            Button {
                if let request { sendAction?(request) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    Text(hint.key)
                        .font(Typography.monospacedSmall)
                        .foregroundStyle(accent)
                        .anatomyPart("queue.hintKey", text: hint.key, font: .small, monospaced: true)
                    Text(hint.label)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.agentSecondaryFg)
                        .anatomyPart("queue.hintLabel", text: hint.label, font: .small)
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(request == nil || sendAction == nil)
            .pointingHandCursor(isEnabled: request != nil && sendAction != nil)
            .accessibilityLabel(Text("\(hint.label), \(hint.key)"))
        }
    }

    private func pendingRow(_ row: Wire.AgentQueue.Row) -> some View {
        let selected = queue.focused && queue.selectedID == row.id
        let request = queue.select(row)
        return HStack(alignment: .top, spacing: Spacing.sm) {
            Button {
                sendAction?(request)
            } label: {
                rowLabel(row, removed: false)
                    .frame(minHeight: 20, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sendAction == nil)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            rowActions(row)
        }
        .padding(.vertical, Spacing.md)
        .padding(.leading, Spacing.lg)
        .padding(.trailing, Spacing.md)
        .background(selected ? accent.opacity(0.10) : theme.agentTextFg.opacity(0.04))
        .overlay(alignment: .leading) {
            if selected {
                Rectangle()
                    .fill(accent)
                    .frame(width: TasksDrawerMetrics.selectionEdgeWidth)
                    .accessibilityHidden(true)
            }
        }
        .clipShape(.rect(cornerRadius: Radius.sm))
    }

    private func removedRow(_ row: Wire.AgentQueue.Row) -> some View {
        rowLabel(row, removed: true)
            .padding(.vertical, Spacing.md)
            .padding(.leading, Spacing.lg)
            .padding(.trailing, Spacing.md)
            .background(theme.agentTextFg.opacity(0.02))
            .clipShape(.rect(cornerRadius: Radius.sm))
    }

    /// Send now, edit and remove act on the row they are drawn on, whatever is selected.
    private func rowActions(_ row: Wire.AgentQueue.Row) -> some View {
        HStack(spacing: Spacing.hairline) {
            if row.sendNow {
                rowAction(
                    row, .sendNow, systemImage: "arrow.up",
                    help: "Send now: Minga reads it after its current step",
                    tint: accent, hoverTint: accent
                )
            }
            rowAction(
                row, .edit, systemImage: "pencil",
                help: "Edit in the composer",
                tint: theme.agentSecondaryFg, hoverTint: theme.agentTextFg
            )
            rowAction(
                row, .remove, systemImage: "xmark",
                help: "Remove, not sent",
                tint: theme.agentSecondaryFg, hoverTint: theme.agentTextFg
            )
        }
        .padding(.vertical, -Spacing.xs)
    }

    private func rowAction(
        _ row: Wire.AgentQueue.Row, _ action: Wire.AgentQueue.Action,
        systemImage: String, help: String, tint: Color, hoverTint: Color
    ) -> some View {
        let request = queue.request(for: action, row: row)
        return QueueRowActionButton(
            systemImage: systemImage, help: help, tint: tint, hoverTint: hoverTint,
            hoverSurface: theme.agentTextFg,
            enabled: request != nil && sendAction != nil
        ) {
            if let request { sendAction?(request) }
        }
    }

    private func rowLabel(_ row: Wire.AgentQueue.Row, removed: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            Text(row.label)
                .font(Typography.font(.body, design: .monospaced))
                .foregroundStyle(theme.agentMutedFg)
                .frame(minWidth: 16, alignment: .leading)
                .anatomyPart("queue.rowLabel", text: row.label, font: .body, monospaced: true)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(row.preview)
                    .font(Typography.font(.emphasis, design: .monospaced))
                    .lineSpacing(Spacing.xs)
                    .foregroundStyle(removed ? theme.agentMutedFg : theme.agentTextFg)
                    .strikethrough(removed)
                    .lineLimit(removed ? Self.removedPreviewLines : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .anatomyPart("queue.rowPreview", text: row.preview, font: .emphasis, monospaced: true)
                if row.moreLines > 0 {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "chevron.down")
                            .font(Typography.font(.caption))
                        Text(row.moreLines == 1 ? "1 more line" : "\(row.moreLines) more lines")
                            .font(Typography.font(.body))
                    }
                    .foregroundStyle(accent)
                }
                if !row.attachments.isEmpty && !removed {
                    attachmentChips(row.attachments)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func attachmentChips(_ labels: [String]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.xs) { chips(labels) }
            VStack(alignment: .leading, spacing: Spacing.xs) { chips(labels) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Attachments: \(labels.joined(separator: ", "))")
    }

    private func chips(_ labels: [String]) -> some View {
        ForEach(labels.indices, id: \.self) { index in
            Label(labels[index], systemImage: "paperclip")
                .font(Typography.font(.body))
                .foregroundStyle(theme.agentTextFg)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.hairline)
                .background(theme.agentTextFg.opacity(0.08), in: .capsule)
        }
    }
}

private struct QueueRowActionButton: View {
    let systemImage: String
    let help: String
    let tint: Color
    let hoverTint: Color
    let hoverSurface: Color
    let enabled: Bool
    let perform: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: perform) {
            Image(systemName: systemImage)
                .font(Typography.font(.emphasis, weight: .medium))
                .foregroundStyle(isHovered && enabled ? hoverTint : tint)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: Radius.md).fill(hoverSurface.opacity(isHovered && enabled ? 0.14 : 0)))
                .contentShape(.rect(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { isHovered = $0 }
        .pointingHandCursor(isEnabled: enabled)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}
