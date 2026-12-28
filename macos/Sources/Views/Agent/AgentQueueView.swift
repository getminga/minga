import MingaProtocol
import SwiftUI

/// One scroll region for the queue, independent of the transcript and composer.
struct AgentQueueView: View {
    let queue: Wire.AgentQueue
    let maximumHeight: CGFloat
    var assetThumbnailCache: AssetThumbnailCache? = nil
    var onOpenImage: ((UInt64, String) -> Void)? = nil
    let sendAction: ViewActionHandler<AgentQueueRequest>?

    @Environment(\.themeColors) private var theme
    @State private var contentHeight: CGFloat?
    @State private var headerHeight: CGFloat = 0

    /// Every row shows the lines the BEAM sends (at most four, line breaks kept); this bounds a removed row to one.
    private static let removedPreviewLines = 1

    private var accent: Color { theme.agentInputBorder }
    private var selectedID: UInt64? {
        queue.focused && maximumHeight > 0 ? queue.selectedRow?.id : nil
    }
    /// Unfocused queues with pending items and no removals collapse into a single dashed outbox strip.
    private var isCollapsed: Bool {
        !queue.focused && !queue.pending.isEmpty && queue.removed.isEmpty && queue.empty == nil
    }
    /// Empty queues with no pending or removed items render as a slim 1-line dashed capsule.
    private var isEmptyCapsule: Bool {
        queue.pending.isEmpty && queue.removed.isEmpty && queue.empty != nil
    }

    var body: some View {
        Group {
            if isCollapsed, let first = queue.pending.first {
                collapsedOutbox(first)
            } else if isEmptyCapsule {
                emptyCapsule
            } else {
                expandedQueue
            }
        }
        .background { Color.clear.anatomyPart("conversation.queue").accessibilityHidden(true).allowsHitTesting(false) }
        .conversationColumn()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(queue.title))
    }

    // MARK: - Empty capsule

    private var emptyCapsule: some View {
        let emptyTitle = queue.empty?.title.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? "Nothing queued"
        let displayTitle = emptyTitle.isEmpty ? "Nothing queued" : emptyTitle

        return HStack(spacing: Spacing.sm) {
            Image(systemName: "clock")
                .font(Typography.font(.body))
                .foregroundStyle(theme.agentMutedFg)
            Text(displayTitle)
                .font(Typography.font(.body))
                .foregroundStyle(theme.agentMutedFg)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .anatomyPart("queue.summary", text: displayTitle, font: .body)

            if !queue.hints.isEmpty {
                HStack(spacing: Spacing.md) { hints }
            }
        }
        .padding(.horizontal, Spacing.lg + Spacing.hairline)
        .padding(.vertical, Spacing.sm)
        .background {
            Capsule().fill(theme.editorBg)
            Capsule().fill(theme.agentTextFg.opacity(0.03))
        }
        .overlay {
            Capsule()
                .strokeBorder(theme.agentCodeBorder.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .allowsHitTesting(false)
        }
    }

    // MARK: - Collapsed outbox strip

    private func collapsedOutbox(_ first: Wire.AgentQueue.Row) -> some View {
        let expand = { _ = sendAction?(queue.select(first)) }
        let extraCount = max(queue.pending.count - 1, 0)
        let preview = singleLinePreview(first.preview)
        let firstImages = (assetThumbnailCache?.messageImages(surface: .queue, messageID: first.id) ?? [])
            .filter { $0.endByte > $0.startByte }

        return VStack(spacing: 0) {
            HStack(spacing: Spacing.sm) {
                Button(action: expand) {
                    HStack(spacing: Spacing.sm) {
                        Image(systemName: "clock")
                            .font(Typography.font(.body))
                            .foregroundStyle(theme.agentMutedFg)
                        if !firstImages.isEmpty, let cache = assetThumbnailCache {
                            InlineMessageTextView(
                                text: first.preview,
                                images: firstImages,
                                font: Typography.font(.emphasis),
                                textColor: theme.agentSecondaryFg,
                                rowLead: Spacing.xs,
                                singleLine: true,
                                themeColors: theme,
                                cache: cache,
                                anatomyPartName: "queue.imageCapsule",
                                onOpen: { image in
                                    onOpenImage?(first.id, image.sha256)
                                }
                            )
                            .anatomyPart("queue.rowPreview", text: first.preview, font: .emphasis)
                        } else {
                            AgentInlineCode.text(preview, step: .emphasis, color: theme.agentSecondaryFg, theme: theme)
                                .textRenderer(InlineCodePillTextRenderer(fillColor: theme.agentCodeBg, borderColor: theme.agentTextFg.opacity(0.08)))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .anatomyPart("queue.rowPreview", text: first.preview, font: .emphasis)
                        }
                        let nonImageAttachmentCount = firstImages.isEmpty
                            ? Int(first.attachmentCount)
                            : max(0, Int(first.attachmentCount) - firstImages.count)
                        if nonImageAttachmentCount > 0 {
                            Label("\(nonImageAttachmentCount)", systemImage: "paperclip")
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.agentMutedFg)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, Spacing.sm)
                                .padding(.vertical, Spacing.hairline)
                                .background(theme.agentTextFg.opacity(0.08), in: Capsule())
                        }
                        if extraCount > 0 {
                            Text("+\(extraCount) queued")
                                .font(Typography.font(.small, weight: .medium))
                                .foregroundStyle(theme.agentMutedFg)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, Spacing.md)
                                .padding(.vertical, Spacing.hairline)
                                .background(theme.agentTextFg.opacity(0.08), in: Capsule())
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(sendAction == nil)
                .pointingHandCursor(isEnabled: sendAction != nil)
                .accessibilityLabel(Text(collapsedAccessibilityLabel(first, extraCount: extraCount)))
                .accessibilityHint(Text("Expands the queued drafts"))

                HStack(spacing: Spacing.xs) {
                    if first.sendNow {
                        sendNowPillButton(first)
                    }
                    rowIconCircleButton(
                        first, .edit, systemImage: "pencil",
                        help: "Edit in the composer", primary: false
                    )
                    rowIconCircleButton(
                        first, .remove, systemImage: "xmark",
                        help: "Remove, not sent", primary: false
                    )
                }
            }
            .padding(.horizontal, Spacing.lg + Spacing.hairline)
            .padding(.vertical, Spacing.sm)
            .background {
                Capsule().fill(theme.editorBg)
                Capsule().fill(theme.agentTextFg.opacity(0.03))
            }
            .overlay {
                Capsule()
                    .strokeBorder(theme.agentCodeBorder.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .allowsHitTesting(false)
            }

            if extraCount > 0 {
                let peekRadius = Radius.md + Radius.sm
                let peekShape = UnevenRoundedRectangle(
                    topLeadingRadius: 0, bottomLeadingRadius: peekRadius,
                    bottomTrailingRadius: peekRadius, topTrailingRadius: 0
                )
                Button(action: expand) {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: 5)
                        .background(theme.editorBg, in: peekShape)
                        .overlay { peekShape.fill(theme.agentTextFg.opacity(0.03)) }
                        .overlay {
                            OutboxPeekBorder(cornerRadius: peekRadius)
                                .stroke(theme.agentCodeBorder.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        }
                        .contentShape(peekShape)
                }
                .buttonStyle(.plain)
                .disabled(sendAction == nil)
                .pointingHandCursor(isEnabled: sendAction != nil)
                .padding(.horizontal, Spacing.xl + Spacing.hairline)
                .accessibilityIdentifier("queue.peek")
                .accessibilityHidden(true)
            }
        }
    }

    private func collapsedAccessibilityLabel(_ first: Wire.AgentQueue.Row, extraCount: Int) -> String {
        let preview = singleLinePreview(first.preview)
        if extraCount > 0 { return "Queued: \(preview), plus \(extraCount) more" }
        return "Queued: \(preview)"
    }

    private func singleLinePreview(_ preview: String) -> String {
        preview
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - Expanded queue

    private var expandedQueue: some View {
        let scrollBudget = max(0, maximumHeight - (headerHeight > 0 ? headerHeight + Spacing.sm : 0))
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            header
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            ScrollViewReader { scroll in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: Spacing.sm) {
                        if let empty = queue.empty {
                            EmptyListPanel(
                                empty: empty, textColor: theme.agentTextFg, accentColor: accent,
                                selectionColor: accent.opacity(0.12), mutedColor: theme.agentMutedFg
                            ) { action in
                                if let request = queue.request(forEmptyAction: action) { sendAction?(request) }
                            }
                            .disabled(sendAction == nil)
                            .padding(.vertical, Spacing.xs)
                            .background(theme.editorBg, in: RoundedRectangle(cornerRadius: Radius.xl))
                            .overlay {
                                RoundedRectangle(cornerRadius: Radius.xl)
                                    .strokeBorder(theme.agentCodeBorder.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                    .allowsHitTesting(false)
                            }
                        }
                        ForEach(queue.pending) { row in
                            pendingCard(row)
                                .id(row.id)
                        }
                        if !queue.removedNote.isEmpty {
                            Text(queue.removedNote)
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.agentSecondaryFg)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, Spacing.xs)
                                .padding(.top, Spacing.hairline)
                                .anatomyPart("queue.removedNote", text: queue.removedNote, font: .small)
                        }
                        ForEach(queue.removed) { row in
                            removedStrip(row)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modernOverlayScrollbars()
                }
                .scrollBounceBehavior(.basedOnSize)
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
                    contentHeight = height
                }
                .onChange(of: selectedID, initial: true) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
            .frame(height: min(scrollBudget, contentHeight ?? scrollBudget))
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Spacing.md) {
                titleAndSummary
                if !queue.hints.isEmpty {
                    Spacer(minLength: Spacing.md)
                    HStack(spacing: Spacing.md) { hints }
                }
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                titleAndSummary
                if !queue.hints.isEmpty {
                    TasksActionFlow(horizontalSpacing: Spacing.md, verticalSpacing: Spacing.xs) {
                        hints
                    }
                }
            }
        }
        .padding(.horizontal, Spacing.xs)
    }

    private var titleAndSummary: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                Image(systemName: "clock")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.agentMutedFg)
                Text(queue.title)
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.agentMutedFg)
                    .anatomyPart("queue.title", text: queue.title, font: .small)
            }
            Text(queue.summary)
                .font(Typography.font(.small))
                .foregroundStyle(theme.agentMutedFg)
                .anatomyPart("queue.summary", text: queue.summary, font: .small)
        }
    }

    private var hints: some View {
        ForEach(queue.hints.indices, id: \.self) { index in
            let hint = queue.hints[index]
            let request = queue.request(for: hint.action)
            QueueInlineHintButton(
                key: hint.key,
                label: hint.label,
                accent: accent,
                enabled: request != nil && sendAction != nil
            ) {
                if let request { sendAction?(request) }
            }
        }
    }

    private func pendingCard(_ row: Wire.AgentQueue.Row) -> some View {
        let selected = queue.focused && queue.selectedID == row.id
        let request = queue.select(row)
        let cardShape = RoundedRectangle(cornerRadius: Radius.xl)

        return HStack(alignment: .top, spacing: Spacing.sm) {
            Button {
                sendAction?(request)
            } label: {
                pendingCardBody(row, selected: selected)
                    .frame(minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(sendAction == nil)
            .pointingHandCursor(isEnabled: sendAction != nil)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)

            HStack(spacing: Spacing.xs) {
                if row.sendNow {
                    if selected {
                        sendNowPillButton(row)
                    } else {
                        rowIconCircleButton(
                            row, .sendNow, systemImage: "arrow.up",
                            help: "Send now: interrupts the current turn and sends immediately", primary: true
                        )
                    }
                }
                rowIconCircleButton(
                    row, .edit, systemImage: "pencil",
                    help: "Edit in the composer", primary: false
                )
                rowIconCircleButton(
                    row, .remove, systemImage: "xmark",
                    help: "Remove, not sent", primary: false
                )
            }
        }
        .padding(.horizontal, Spacing.lg + Spacing.hairline)
        .padding(.vertical, Spacing.md)
        .background {
            if selected {
                cardShape.fill(accent.opacity(0.10))
            } else {
                cardShape.fill(theme.editorBg)
                cardShape.fill(theme.agentTextFg.opacity(0.03))
            }
        }
        .overlay {
            if selected {
                cardShape
                    .strokeBorder(accent, lineWidth: 1)
                    .allowsHitTesting(false)
            } else {
                cardShape
                    .strokeBorder(theme.agentCodeBorder.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .allowsHitTesting(false)
            }
        }
    }

    private func pendingCardBody(_ row: Wire.AgentQueue.Row, selected: Bool) -> some View {
        let isCodeLike = row.preview.contains("\n") || row.preview.hasPrefix("  ")
        let previewColor = selected ? theme.agentTextFg : theme.agentSecondaryFg
        let rowImages = (assetThumbnailCache?.messageImages(surface: .queue, messageID: row.id) ?? [])
            .filter { $0.endByte > $0.startByte }
        let nonImageAttachments = Self.remainingAttachments(row.attachments, placedImageCount: rowImages.count)
        return HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
            Image(systemName: "clock")
                .font(Typography.font(.body))
                .foregroundStyle(selected ? accent : theme.agentMutedFg)
            Text(row.label)
                .font(Typography.monospacedSmall)
                .foregroundStyle(theme.agentMutedFg)
                .anatomyPart("queue.rowLabel", text: row.label, font: .small, monospaced: true)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if !rowImages.isEmpty, let cache = assetThumbnailCache {
                    InlineMessageTextView(
                        text: row.preview,
                        images: rowImages,
                        font: Typography.font(.emphasis),
                        textColor: previewColor,
                        rowLead: Spacing.xs,
                        themeColors: theme,
                        cache: cache,
                        anatomyPartName: "queue.imageCapsule",
                        onOpen: { image in
                            onOpenImage?(row.id, image.sha256)
                        }
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .anatomyPart("queue.rowPreview", text: row.preview, font: .emphasis)
                } else if isCodeLike {
                    Text(row.preview)
                        .font(Typography.font(.emphasis, design: .monospaced))
                        .lineSpacing(Spacing.xs)
                        .foregroundStyle(previewColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.xs)
                        .background(theme.agentCodeBg.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.sm))
                        .anatomyPart("queue.rowPreview", text: row.preview, font: .emphasis, monospaced: true)
                } else {
                    AgentInlineCode.text(row.preview, step: .emphasis, color: previewColor, theme: theme)
                        .textRenderer(InlineCodePillTextRenderer(fillColor: theme.agentCodeBg, borderColor: theme.agentTextFg.opacity(0.08)))
                        .lineSpacing(Spacing.xs)
                        .fixedSize(horizontal: false, vertical: true)
                        .anatomyPart("queue.rowPreview", text: row.preview, font: .emphasis)
                }
                if row.moreLines > 0 {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "chevron.down")
                            .font(Typography.font(.caption))
                        Text("+\(row.moreLines) more \(row.moreLines == 1 ? "line" : "lines")")
                            .font(Typography.font(.body))
                    }
                    .foregroundStyle(accent)
                }
                if !nonImageAttachments.isEmpty {
                    attachmentChips(nonImageAttachments)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func removedStrip(_ row: Wire.AgentQueue.Row) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.xl)
        return HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
            Text(row.label)
                .font(Typography.monospacedSmall)
                .foregroundStyle(theme.agentMutedFg)
                .anatomyPart("queue.rowLabel", text: row.label, font: .small, monospaced: true)
            Text(row.preview)
                .font(Typography.font(.body))
                .foregroundStyle(theme.agentMutedFg)
                .strikethrough()
                .lineLimit(Self.removedPreviewLines)
                .frame(maxWidth: .infinity, alignment: .leading)
                .anatomyPart("queue.rowPreview", text: row.preview, font: .body)
        }
        .padding(.horizontal, Spacing.lg + Spacing.hairline)
        .padding(.vertical, Spacing.sm)
        .background(theme.agentTextFg.opacity(0.03), in: shape)
        .overlay {
            shape.strokeBorder(theme.agentCodeBorder.opacity(0.35), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func sendNowPillButton(_ row: Wire.AgentQueue.Row) -> some View {
        let request = queue.request(for: .sendNow, row: row)
        return QueueSendPillButton(
            accent: accent,
            help: "Send now: interrupts the current turn and sends immediately",
            enabled: request != nil && sendAction != nil
        ) {
            if let request { sendAction?(request) }
        }
    }

    private func rowIconCircleButton(
        _ row: Wire.AgentQueue.Row, _ action: Wire.AgentQueue.Action,
        systemImage: String, help: String, primary: Bool
    ) -> some View {
        let request = queue.request(for: action, row: row)
        return QueueCircleActionButton(
            systemImage: systemImage, help: help, primary: primary, accent: accent,
            enabled: request != nil && sendAction != nil
        ) {
            if let request { sendAction?(request) }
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
                .font(Typography.font(.small))
                .foregroundStyle(theme.agentTextFg)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.hairline)
                .background(theme.agentTextFg.opacity(0.08), in: .capsule)
        }
    }

    /// Deducts only the `placedImageCount` inline-rendered `"Image"` chips so off-preview images keep their chip.
    private static func remainingAttachments(_ labels: [String], placedImageCount: Int) -> [String] {
        guard placedImageCount > 0 else { return labels }
        var toSkip = placedImageCount
        return labels.filter { label in
            if toSkip > 0, label == "Image" {
                toSkip -= 1
                return false
            }
            return true
        }
    }
}

private struct OutboxPeekBorder: Shape {
    let cornerRadius: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        let r = min(cornerRadius, min(rect.width / 2, rect.height))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
        path.addArc(
            center: CGPoint(x: rect.minX + r, y: rect.maxY - r),
            radius: r, startAngle: .degrees(180), endAngle: .degrees(90), clockwise: true
        )
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.maxY))
        path.addArc(
            center: CGPoint(x: rect.maxX - r, y: rect.maxY - r),
            radius: r, startAngle: .degrees(90), endAngle: .degrees(0), clockwise: true
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        return path
    }
}

private struct QueueInlineHintButton: View {
    let key: String
    let label: String
    let accent: Color
    let enabled: Bool
    let perform: () -> Void

    @Environment(\.themeColors) private var theme
    @State private var isHovered = false

    var body: some View {
        Button(action: perform) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                Text(key)
                    .font(Typography.monospacedSmall)
                    .foregroundStyle(accent)
                    .anatomyPart("queue.hintKey", text: key, font: .small, monospaced: true)
                Text(label)
                    .font(Typography.font(.small))
                    .foregroundStyle(isHovered && enabled ? theme.agentTextFg : theme.agentMutedFg)
                    .anatomyPart("queue.hintLabel", text: label, font: .small)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!enabled)
        .onHover { isHovered = $0 }
        .pointingHandCursor(isEnabled: enabled)
        .accessibilityLabel(Text("\(label), \(key)"))
    }
}

private struct QueueSendPillButton: View {
    let accent: Color
    let help: String
    let enabled: Bool
    let perform: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: perform) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "arrow.up")
                    .font(Typography.font(.small, weight: .semibold))
                Text("Send now")
                    .font(Typography.font(.small, weight: .semibold))
            }
            .foregroundStyle(accent)
            .padding(.horizontal, Spacing.md)
            .frame(height: 24)
            .background(accent.opacity(isHovered && enabled ? 0.26 : 0.16), in: RoundedRectangle(cornerRadius: Radius.md))
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!enabled)
        .onHover { isHovered = $0 }
        .pointingHandCursor(isEnabled: enabled)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}

private struct QueueCircleActionButton: View {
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
        return activeHover ? theme.agentTextFg : theme.agentMutedFg
    }

    private var fillColor: Color {
        if primary { return accent.opacity(activeHover ? 0.26 : 0.16) }
        return theme.agentTextFg.opacity(activeHover ? 0.08 : 0)
    }

    var body: some View {
        Button(action: perform) {
            Image(systemName: systemImage)
                .font(Typography.font(.body, weight: primary ? .semibold : .medium))
                .foregroundStyle(iconColor)
                .frame(width: 24, height: 24)
                .background(fillColor, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { isHovered = $0 }
        .pointingHandCursor(isEnabled: enabled)
        .help(help)
        .accessibilityLabel(Text(help))
    }
}
