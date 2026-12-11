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

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: Spacing.xs) {
                    header
                    if let empty = queue.empty {
                        EmptyListPanel(
                            empty: empty, textColor: theme.agentTextFg, accentColor: theme.agentTextFg,
                            selectionColor: theme.agentTextFg, mutedColor: theme.agentTextFg, selectedTextColor: theme.agentCodeBg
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
                            .foregroundStyle(theme.agentTextFg)
                            .fixedSize(horizontal: false, vertical: true)
                            .anatomyPart("queue.removedNote", text: queue.removedNote, font: .small)
                    }
                    ForEach(queue.removed) { row in
                        rowLabel(row, removed: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.sm)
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
        .padding(.horizontal, Spacing.lg)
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
        .padding(.bottom, Spacing.xs)
    }

    private var titleAndSummary: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            Text(queue.title)
                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.agentTextFg)
                .anatomyPart("queue.title", text: queue.title, font: .small, monospaced: true)
            Text(queue.summary)
                .font(Typography.font(.small, design: .monospaced))
                .foregroundStyle(theme.agentTextFg)
                .anatomyPart("queue.summary", text: queue.summary, font: .small, monospaced: true)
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
                        .font(Typography.font(.small, weight: .bold, design: .monospaced))
                        .foregroundStyle(theme.agentTextFg)
                        .anatomyPart("queue.hintKey", text: hint.key, font: .small, monospaced: true)
                    Text(hint.label)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.agentTextFg)
                        .anatomyPart("queue.hintLabel", text: hint.label, font: .small)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(request == nil || sendAction == nil)
            .accessibilityLabel(Text("\(hint.label), \(hint.key)"))
        }
    }

    private func pendingRow(_ row: Wire.AgentQueue.Row) -> some View {
        let selected = queue.focused && queue.selectedID == row.id
        let request = queue.select(row)
        return HStack(alignment: .top, spacing: Spacing.xs) {
            Button {
                sendAction?(request)
            } label: {
                rowLabel(row, removed: false, selected: selected)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sendAction == nil)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            rowActions(row, selected: selected)
        }
        // Each row is its own subtle area; the selected one fills with the text colour, so it reads by shape and fill.
        .background(selected ? theme.agentTextFg : theme.agentTextFg.opacity(0.04), in: .rect(cornerRadius: Radius.sm))
        .overlay(alignment: .leading) {
            // The selection is marked by shape as well as colour, the way the TUI leads it with a marker.
            if selected {
                Capsule()
                    .fill(accent)
                    .frame(width: Spacing.hairline)
                    .padding(.vertical, Spacing.hairline)
                    .accessibilityHidden(true)
            }
        }
    }

    /// Send now, edit and remove act on the row they are drawn on, whatever is selected.
    private func rowActions(_ row: Wire.AgentQueue.Row, selected: Bool) -> some View {
        HStack(spacing: Spacing.xs) {
            if row.sendNow {
                rowAction(row, .sendNow, systemImage: "arrow.up", help: "Send now: Minga reads it after its current step")
            }
            rowAction(row, .edit, systemImage: "pencil", help: "Edit in the composer")
            rowAction(row, .remove, systemImage: "xmark", help: "Remove, not sent")
        }
        .foregroundStyle(selected ? theme.agentCodeBg : theme.agentTextFg)
        .padding(.vertical, Spacing.hairline)
        .padding(.trailing, Spacing.xs)
    }

    private func rowAction(_ row: Wire.AgentQueue.Row, _ action: Wire.AgentQueue.Action, systemImage: String, help: String) -> some View {
        let request = queue.request(for: action, row: row)
        return Button {
            if let request { sendAction?(request) }
        } label: {
            Image(systemName: systemImage)
                .font(Typography.font(.caption, weight: .semibold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(request == nil || sendAction == nil)
        .help(help)
        .accessibilityLabel(Text(help))
    }

    private func rowLabel(_ row: Wire.AgentQueue.Row, removed: Bool, selected: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
            Text(row.label)
                .font(Typography.monospacedSmall)
                .frame(minWidth: 18, alignment: .leading)
                .anatomyPart("queue.rowLabel", text: row.label, font: .small, monospaced: true)
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                Text(row.preview)
                    .font(Typography.font(.small, design: .monospaced))
                    .strikethrough(removed)
                    .lineLimit(removed ? Self.removedPreviewLines : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .anatomyPart("queue.rowPreview", text: row.preview, font: .small, monospaced: true)
                if row.moreLines > 0 {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "chevron.down")
                            .font(Typography.font(.micro))
                        Text(row.moreLines == 1 ? "1 more line" : "\(row.moreLines) more lines")
                            .font(Typography.font(.caption))
                    }
                    .foregroundStyle(selected ? theme.agentCodeBg : theme.agentInputBorder)
                }
                if !row.attachments.isEmpty && !removed {
                    attachmentChips(row.attachments)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(selected ? theme.agentCodeBg : theme.agentTextFg)
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, Spacing.hairline)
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
                .font(Typography.font(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.hairline)
                .background(theme.agentTextFg.opacity(0.08), in: .capsule)
        }
    }
}
