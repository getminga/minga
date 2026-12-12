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
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Spacing.md) {
                titleAndSummary
                if !queue.hints.isEmpty {
                    Spacer(minLength: Spacing.md)
                    HStack(spacing: Spacing.xs) { hints }
                }
            }
            VStack(alignment: .leading, spacing: Spacing.sm) {
                titleAndSummary
                if !queue.hints.isEmpty {
                    TasksActionFlow(horizontalSpacing: Spacing.xs, verticalSpacing: Spacing.xs) {
                        hints
                    }
                }
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.xs)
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
            QueueHintPill(
                key: hint.key,
                label: hint.label,
                accent: accent,
                enabled: request != nil && sendAction != nil
            ) {
                if let request { sendAction?(request) }
            }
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
        HStack(spacing: Spacing.xs) {
            if row.sendNow {
                rowAction(
                    row, .sendNow, systemImage: "arrow.up",
                    help: "Send now: Minga reads it after its current step",
                    primary: true
                )
            }
            rowAction(
                row, .edit, systemImage: "pencil",
                help: "Edit in the composer",
                primary: false
            )
            rowAction(
                row, .remove, systemImage: "xmark",
                help: "Remove, not sent",
                primary: false
            )
        }
        .padding(.vertical, -Spacing.xs)
    }

    private func rowAction(
        _ row: Wire.AgentQueue.Row, _ action: Wire.AgentQueue.Action,
        systemImage: String, help: String, primary: Bool
    ) -> some View {
        let request = queue.request(for: action, row: row)
        return QueueRowActionButton(
            systemImage: systemImage, help: help, primary: primary, accent: accent,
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

private struct QueueHintPill: View {
    let key: String
    let label: String
    let accent: Color
    let enabled: Bool
    let perform: () -> Void

    @Environment(\.themeColors) private var theme
    @State private var isHovered = false

    var body: some View {
        Button(action: perform) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                Text(label)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.agentTextFg)
                    .lineLimit(1)
                    .anatomyPart("queue.hintLabel", text: label, font: .body)
                Text(key)
                    .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .anatomyPart("queue.hintKey", text: key, font: .body, monospaced: true)
            }
            .padding(.horizontal, OutputDrawerMetrics.pillSide)
            .frame(height: OutputDrawerMetrics.pillHeight)
            .background(
                RoundedRectangle(cornerRadius: Radius.xl)
                    .fill(theme.agentTextFg.opacity(isHovered && enabled ? 0.14 : OutputDrawerFill.chip))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.xl)
                    .strokeBorder(theme.agentCodeBorder.opacity(isHovered && enabled ? 0.70 : 0.45), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.xl))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!enabled)
        .onHover { isHovered = $0 }
        .pointingHandCursor(isEnabled: enabled)
        .accessibilityLabel(Text("\(label), \(key)"))
    }
}

private struct QueueRowActionButton: View {
    let systemImage: String
    let help: String
    let primary: Bool
    let accent: Color
    let enabled: Bool
    let perform: () -> Void

    @Environment(\.themeColors) private var theme
    @State private var isHovered = false

    private var activeHover: Bool { isHovered && enabled }

    private var iconColor: Color {
        if primary { return accent }
        return activeHover ? theme.agentTextFg : theme.agentSecondaryFg
    }

    private var fillColor: Color {
        if primary { return accent.opacity(activeHover ? 0.26 : 0.16) }
        return theme.agentTextFg.opacity(activeHover ? 0.14 : 0.07)
    }

    private var borderColor: Color {
        if primary { return accent.opacity(activeHover ? 0.60 : 0.35) }
        return theme.agentCodeBorder.opacity(activeHover ? 0.65 : 0.40)
    }

    var body: some View {
        Button(action: perform) {
            Image(systemName: systemImage)
                .font(Typography.font(.emphasis, weight: primary ? .semibold : .medium))
                .foregroundStyle(iconColor)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: Radius.md).fill(fillColor))
                .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(borderColor, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { isHovered = $0 }
        .pointingHandCursor(isEnabled: enabled)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}
