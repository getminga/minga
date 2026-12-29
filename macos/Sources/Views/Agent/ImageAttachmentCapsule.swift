import MingaProtocol
import SwiftUI

/// Shared colour and label helpers for inline image capsules, matching `CoreTextMetalRenderer+InlineObjects`
/// and `design/boards/Composer_Image.dc.html` (#5298, #5299).
public enum ImageCapsuleStyle {
    /// Returns the rest (30%) or hover (48%) overlay opacity of `text_muted` over `surface`.
    public static func overlayOpacity(hovered: Bool) -> Double {
        hovered ? 0.48 : 0.30
    }

    /// Strips terminal brackets and icon prefixes (`"[Image 1]"` → `"Image 1"`), matching the composer capsule.
    nonisolated public static func caption(for label: String) -> String {
        if let open = label.firstIndex(of: "["), let close = label.lastIndex(of: "]"), open < close {
            let start = label.index(after: open)
            return String(label[start..<close])
        }
        return label.trimmingCharacters(in: .whitespaces)
    }
}

/// Pure UTF-8 byte-span splitter for sent and queued messages carrying inline images (#5299).
nonisolated public enum MessageImageSegments {
    nonisolated public enum Segment: Equatable, Sendable {
        case text(String)
        case image(MessageImageAttachment)
    }

    /// Splits `text` at the ordered UTF-8 byte spans in `images`.
    /// Invalid or overlapping spans are skipped gracefully so malformed offsets never crash rendering.
    nonisolated public static func split(text: String, images: [MessageImageAttachment]) -> [Segment] {
        guard !images.isEmpty else {
            return text.isEmpty ? [] : [.text(text)]
        }

        let utf8 = text.utf8
        let totalBytes = utf8.count
        let ordered = images.sorted {
            if $0.startByte != $1.startByte { return $0.startByte < $1.startByte }
            return $0.endByte < $1.endByte
        }

        var segments: [Segment] = []
        var cursorByte = 0

        for image in ordered {
            let start = Int(image.startByte)
            let end = Int(image.endByte)
            guard start >= cursorByte, end > start, end <= totalBytes else { continue }
            guard let cursorIndex = utf8Index(in: text, byteOffset: cursorByte),
                  let startIndex = utf8Index(in: text, byteOffset: start),
                  let endIndex = utf8Index(in: text, byteOffset: end) else {
                continue
            }

            if start > cursorByte {
                segments.append(.text(String(text[cursorIndex..<startIndex])))
            }
            segments.append(.image(image))
            cursorByte = end
            _ = endIndex
        }

        if cursorByte < totalBytes, let cursorIndex = utf8Index(in: text, byteOffset: cursorByte) {
            segments.append(.text(String(text[cursorIndex...])))
        }

        return segments
    }

    /// Breaks a text fragment into wrap-friendly pieces while keeping spaces attached so flow layout preserves spacing.
    nonisolated static func wrapChunks(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var chunks: [String] = []
        var current = ""
        for char in text {
            current.append(char)
            if char == " " || char == "\t" {
                chunks.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    nonisolated private static func utf8Index(in text: String, byteOffset: Int) -> String.Index? {
        let utf8 = text.utf8
        guard byteOffset >= 0, byteOffset <= utf8.count else { return nil }
        let idx = utf8.index(utf8.startIndex, offsetBy: byteOffset)
        return String.Index(idx, within: text)
    }
}

/// Inline image capsule used in sent transcript messages and queued messages (#5299),
/// sharing colors, thumbnail cache, and preview popover with the composer (#5298).
public struct ImageAttachmentCapsule: View {
    public let label: String
    public let filename: String
    public let mediaType: String
    public let byteSize: UInt32
    public let sha256: String
    public let available: Bool
    public let themeColors: ThemeColors
    public let cache: AssetThumbnailCache
    public let anatomyPartName: String?
    public let onOpen: () -> Void

    @State private var capsuleHovered = false
    @State private var popoverHovered = false
    @State private var showingPopover = false
    @State private var hoverTask: Task<Void, Never>?

    public init(
        label: String,
        filename: String,
        mediaType: String,
        byteSize: UInt32,
        sha256: String,
        available: Bool,
        themeColors: ThemeColors,
        cache: AssetThumbnailCache,
        anatomyPartName: String? = nil,
        onOpen: @escaping () -> Void
    ) {
        self.label = label
        self.filename = filename
        self.mediaType = mediaType
        self.byteSize = byteSize
        self.sha256 = sha256
        self.available = available
        self.themeColors = themeColors
        self.cache = cache
        self.anatomyPartName = anatomyPartName
        self.onOpen = onOpen
    }

    public var body: some View {
        let decoded = available ? cache.image(forSHA256: sha256) : nil
        let fg = themeColors.roleColor(available ? .text : .textMuted)
        let muted = themeColors.roleColor(.textMuted)
        let caption = ImageCapsuleStyle.caption(for: label)
        let displayLabel = available ? caption : "\(caption) (no longer available)"

        let capsuleBody = HStack(spacing: Spacing.xs) {
            if let decoded {
                Image(decorative: decoded.thumbnail, scale: 2.0)
                    .resizable()
                    .frame(width: Typography.Step.body.rawValue, height: Typography.Step.body.rawValue)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
            } else {
                Image(systemName: available ? "photo" : "exclamationmark.triangle")
                    .font(Typography.font(.caption))
                    .foregroundStyle(muted)
                    .frame(width: Typography.Step.body.rawValue, height: Typography.Step.body.rawValue)
            }

            Text(displayLabel)
                .font(Typography.font(.small, weight: .medium))
                .foregroundStyle(fg)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, Spacing.sm)
        .padding(.vertical, Spacing.hairline)
        .background(
            ZStack {
                Capsule().fill(themeColors.roleColor(.surface))
                Capsule().fill(
                    themeColors.roleColor(.textMuted)
                        .opacity(ImageCapsuleStyle.overlayOpacity(hovered: capsuleHovered && available))
                )
            }
        )
        .contentShape(Capsule())
        .onHover { isHovering in
            capsuleHovered = isHovering
            scheduleHoverUpdate()
        }
        .highPriorityGesture(
            TapGesture().onEnded {
                guard available else { return }
                hoverTask?.cancel()
                showingPopover.toggle()
            }
        )
        .popover(isPresented: $showingPopover, arrowEdge: .top) {
            ImagePreviewPopover(
                preview: decoded?.preview,
                filename: filename,
                details: AssetThumbnailCache.formatDetails(
                    image: decoded,
                    mediaType: mediaType,
                    byteSize: byteSize
                ),
                themeColors: themeColors,
                onOpen: {
                    showingPopover = false
                    onOpen()
                },
                onHoverChanged: { isHovering in
                    popoverHovered = isHovering
                    scheduleHoverUpdate()
                }
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(caption: caption, decoded: decoded))
        .accessibilityAddTraits(available ? .isButton : [])

        if let anatomyPartName {
            capsuleBody.anatomyPart(anatomyPartName, text: displayLabel, font: .small)
        } else {
            capsuleBody
        }
    }

    private func scheduleHoverUpdate() {
        hoverTask?.cancel()
        if capsuleHovered || popoverHovered {
            guard available, !showingPopover else { return }
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                showingPopover = true
            }
        } else if showingPopover {
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                if !capsuleHovered && !popoverHovered {
                    showingPopover = false
                }
            }
        }
    }

    private func accessibilityText(caption: String, decoded: DecodedAssetImage?) -> String {
        if !available {
            return "\(caption), no longer available"
        }
        let details = AssetThumbnailCache.formatDetails(image: decoded, mediaType: mediaType, byteSize: byteSize)
        return "\(caption), \(filename), \(details)"
    }
}

/// Renders a sent or queued message's text with interactive `ImageAttachmentCapsule` views inline at their byte spans (#5299).
struct InlineMessageTextView: View {
    let text: String
    let images: [MessageImageAttachment]
    let font: Font
    let textColor: Color
    let rowLead: CGFloat
    var singleLine: Bool = false
    var inlineMarkdownFontSize: CGFloat? = nil
    let themeColors: ThemeColors
    let cache: AssetThumbnailCache
    var anatomyPartName: String? = nil
    let onOpen: (MessageImageAttachment) -> Void

    private enum InlineItem: Identifiable {
        case text(id: Int, String)
        case styledRuns(id: Int, [AgentInlineRun], leadingCodePad: Bool)
        case image(id: Int, MessageImageAttachment)

        var id: Int {
            switch self {
            case .text(let id, _), .styledRuns(let id, _, _), .image(let id, _): id
            }
        }
    }

    var body: some View {
        if singleLine {
            HStack(alignment: .center, spacing: 0) {
                ForEach(singleLineItems()) { item in
                    itemView(item, singleLine: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let paragraphs = paragraphItems()
            VStack(alignment: .leading, spacing: rowLead) {
                ForEach(paragraphs.indices, id: \.self) { index in
                    InlineMessageFlowLayout(verticalSpacing: rowLead) {
                        ForEach(paragraphs[index]) { item in
                            itemView(item, singleLine: false)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder
    private func itemView(_ item: InlineItem, singleLine: Bool) -> some View {
        switch item {
        case .text(_, let chunk):
            Text(chunk)
                .font(font)
                .foregroundStyle(textColor)
                .lineLimit(singleLine ? 1 : nil)
                .fixedSize(horizontal: false, vertical: true)
        case .styledRuns(_, let runs, let leadingCodePad):
            let fontSize = inlineMarkdownFontSize ?? ConversationMetrics.proseFontSize
            let pillPad = leadingCodePad ? InlineCodePillTextRenderer.horizontalPad : 0
            AgentInlineCode.text(runs: runs, fontSize: fontSize, color: textColor, theme: themeColors)
                .textRenderer(InlineCodePillTextRenderer(
                    fillColor: themeColors.agentCodeBg,
                    borderColor: themeColors.agentTextFg.opacity(0.08),
                    leadingPadding: pillPad
                ))
                .lineLimit(singleLine ? 1 : nil)
                .fixedSize(horizontal: false, vertical: true)
        case .image(_, let image):
            ImageAttachmentCapsule(
                label: image.label,
                filename: image.filename,
                mediaType: image.mediaType,
                byteSize: image.byteSize,
                sha256: image.sha256,
                available: image.available,
                themeColors: themeColors,
                cache: cache,
                anatomyPartName: anatomyPartName,
                onOpen: { onOpen(image) }
            )
            .padding(.horizontal, Spacing.hairline)
        }
    }

    private func singleLineItems() -> [InlineItem] {
        var result: [InlineItem] = []
        var nextID = 0

        if inlineMarkdownFontSize != nil {
            var pendingRuns: [AgentInlineRun] = []
            func flushRuns() {
                guard !pendingRuns.isEmpty else { return }
                let needsLeadingPad = pendingRuns.first?.code == true && !result.isEmpty
                result.append(.styledRuns(id: nextID, pendingRuns, leadingCodePad: needsLeadingPad))
                nextID += 1
                pendingRuns.removeAll(keepingCapacity: true)
            }
            for segment in AgentInlineCode.parseSegments(text: text, images: images) {
                switch segment {
                case .run(let run):
                    let collapsed = run.text
                        .replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\t", with: " ")
                    if !collapsed.isEmpty {
                        pendingRuns.append(AgentInlineRun(text: collapsed, bold: run.bold, italic: run.italic, code: run.code))
                    }
                case .image(let image):
                    flushRuns()
                    result.append(.image(id: nextID, image))
                    nextID += 1
                }
            }
            flushRuns()
            return result
        }

        for segment in MessageImageSegments.split(text: text, images: images) {
            switch segment {
            case .text(let fragment):
                let collapsed = fragment
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\t", with: " ")
                if !collapsed.isEmpty {
                    result.append(.text(id: nextID, collapsed))
                    nextID += 1
                }
            case .image(let image):
                result.append(.image(id: nextID, image))
                nextID += 1
            }
        }
        return result
    }

    private func paragraphItems() -> [[InlineItem]] {
        var paragraphs: [[InlineItem]] = [[]]
        var nextID = 0

        if inlineMarkdownFontSize != nil {
            var pendingRuns: [AgentInlineRun] = []
            func flushRuns() {
                guard !pendingRuns.isEmpty else { return }
                for group in AgentInlineCode.wordGroups(from: pendingRuns) {
                    let needsLeadingPad = group.first?.code == true && !paragraphs[paragraphs.count - 1].isEmpty
                    paragraphs[paragraphs.count - 1].append(.styledRuns(id: nextID, group, leadingCodePad: needsLeadingPad))
                    nextID += 1
                }
                pendingRuns.removeAll(keepingCapacity: true)
            }
            for segment in AgentInlineCode.parseSegments(text: text, images: images) {
                switch segment {
                case .run(let run):
                    let lines = run.text.split(separator: "\n", omittingEmptySubsequences: false)
                    for (lineIdx, rawLine) in lines.enumerated() {
                        if lineIdx > 0 {
                            flushRuns()
                            paragraphs.append([])
                        }
                        if !rawLine.isEmpty {
                            pendingRuns.append(AgentInlineRun(text: String(rawLine), bold: run.bold, italic: run.italic, code: run.code))
                        }
                    }
                case .image(let image):
                    flushRuns()
                    paragraphs[paragraphs.count - 1].append(.image(id: nextID, image))
                    nextID += 1
                }
            }
            flushRuns()
            return paragraphs
        }

        for segment in MessageImageSegments.split(text: text, images: images) {
            switch segment {
            case .text(let fragment):
                let lines = fragment.split(separator: "\n", omittingEmptySubsequences: false)
                for (lineIdx, rawLine) in lines.enumerated() {
                    if lineIdx > 0 {
                        paragraphs.append([])
                    }
                    for chunk in MessageImageSegments.wrapChunks(String(rawLine)) {
                        paragraphs[paragraphs.count - 1].append(.text(id: nextID, chunk))
                        nextID += 1
                    }
                }
            case .image(let image):
                paragraphs[paragraphs.count - 1].append(.image(id: nextID, image))
                nextID += 1
            }
        }

        return paragraphs
    }
}

/// Flow layout that wraps inline text chunks and image capsules cleanly across lines with vertical centering per line.
private struct InlineMessageFlowLayout: Layout {
    let verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .greatestFiniteMagnitude
        return arrange(width: width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, arrangement.frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var lines: [[(index: Int, size: CGSize)]] = [[]]
        var lineWidths: [CGFloat] = [0]
        var lineHeights: [CGFloat] = [0]

        for (index, subview) in subviews.enumerated() {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = ideal.width <= width
                ? ideal
                : subview.sizeThatFits(ProposedViewSize(width: width, height: nil))

            let currentWidth = lineWidths[lines.count - 1]
            if currentWidth > 0 && currentWidth + size.width > width {
                lines.append([])
                lineWidths.append(0)
                lineHeights.append(0)
            }

            let lineIdx = lines.count - 1
            lines[lineIdx].append((index: index, size: size))
            lineWidths[lineIdx] += size.width
            lineHeights[lineIdx] = max(lineHeights[lineIdx], size.height)
        }

        var frames = Array(repeating: CGRect.zero, count: subviews.count)
        var y: CGFloat = 0
        var usedWidth: CGFloat = 0

        for (lineIdx, items) in lines.enumerated() {
            let lineHeight = lineHeights[lineIdx]
            var x: CGFloat = 0
            for item in items {
                let itemY = y + (lineHeight - item.size.height) / 2
                frames[item.index] = CGRect(origin: CGPoint(x: x, y: itemY), size: item.size)
                x += item.size.width
            }
            usedWidth = max(usedWidth, x)
            if lineIdx < lines.count - 1 {
                y += lineHeight + verticalSpacing
            } else {
                y += lineHeight
            }
        }

        return (CGSize(width: usedWidth, height: y), frames)
    }
}
