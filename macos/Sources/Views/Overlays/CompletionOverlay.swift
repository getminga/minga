/// Floating completion popup matching Zed's overlay aesthetic.
///
/// Rounded corners, dark background, subtle border. Positioned near
/// the cursor in the Metal editor view. Items show kind indicators
/// and detail text.

import SwiftUI
import MingaProtocol

public struct CompletionOverlay: View {
    public enum Action: Equatable, Sendable {
        case select(generation: UInt32, itemID: String)
    }

    public init(state: CompletionState, sendAction: ViewActionHandler<Action>?) {
        self.state = state
        self.sendAction = sendAction
    }
    public let state: CompletionState
    @Environment(\.themeColors) private var theme

    @Environment(\.anchoredOverlayContext) private var overlayContext
    public let sendAction: ViewActionHandler<Action>?

    private let maxVisibleItems = 10
    private let itemHeight: CGFloat = ConversationMetrics.completionRowHeight
    private let listVerticalPadding: CGFloat = Spacing.xs
    private let popupWidth: CGFloat = 340

    @State private var hoveredItemId: String? = nil
    @AccessibilityFocusState private var accessibilityFocus: CompletionAccessibilityIdentity?

    private let docPaneMaxHeight: CGFloat = 160
    @State private var docTextHeight: CGFloat = 0

    public var body: some View {
        Group {
            if let content = state.content, !content.items.isEmpty {
                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: content.items.count > maxVisibleItems) {
                            LazyVStack(spacing: 0) {
                                ForEach(content.items.prefix(maxVisibleItems)) { item in
                                    completionRow(item, content: content)
                                }
                            }
                            .padding(.vertical, listVerticalPadding)
                            .modernOverlayScrollbars()
                        }
                        .onChange(of: content.effectiveSelectedItemID) { _, newID in
                            withAnimation(nil) {
                                proxy.scrollTo(newID, anchor: .center)
                            }
                        }
                    }
                    .frame(maxHeight: CGFloat(min(content.items.count, maxVisibleItems)) * itemHeight + listVerticalPadding * 2)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Completion choices")
                    .accessibilityValue(content.items.count == 1 ? "1 choice" : "\(content.items.count) choices")

                    // Documentation preview for the selected item. Renders only when the
                    // item carries docs, so items without docs show no pane (no layout
                    // shift).
                    documentationPane(content)
                }
                .frame(width: popupWidth)
                .background(
                    RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius)
                        .fill(theme.popupBg)
                        .shadow(color: .black.opacity(0.4), radius: 12, y: overlayContext.shadowYOffset)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius)
                        .strokeBorder(theme.popupBorder.opacity(0.5), lineWidth: Spacing.pixel)
                )
                .padding(Spacing.xs)
            }
        }
        .onAppear {
            updateAccessibilityFocus()
        }
        .onChange(of: completionSelectionSignature) { _, _ in
            updateAccessibilityFocus()
        }
    }

    @ViewBuilder
    private func documentationPane(_ content: CompletionContent) -> some View {
        if !content.documentation.isEmpty {
            let maxDocHeight = overlayContext.maxHeight.isFinite
                ? min(docPaneMaxHeight, max(Spacing.panel * 2, overlayContext.maxHeight * 0.4))
                : docPaneMaxHeight
            Divider()
                .overlay(theme.popupBorder.opacity(0.4))
            ScrollView(.vertical, showsIndicators: true) {
                // The same styled text view hover uses, so Markdown looks alike on both.
                HoverSelectableDocument(content: .document(lines: content.documentation), theme: theme, maximumWidth: popupWidth - 2 * Spacing.lg, sendAction: nil, selectable: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Spacing.lg)
                    .padding(.vertical, Spacing.md)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { docTextHeight = $0 }
                    .modernOverlayScrollbars()
            }
            // A scroll view takes all the height it is offered, so size it to its text.
            .frame(height: min(docTextHeight, maxDocHeight))
        }
    }

    @ViewBuilder
    private func completionRow(_ item: CompletionItem, content: CompletionContent) -> some View {
        let isSelected: Bool = item.id == content.effectiveSelectedItemID
        let identity: CompletionAccessibilityIdentity = accessibilityIdentity(for: item, content: content)
        let labelBaseColor: Color = isSelected ? theme.popupSelFg : theme.popupFg
        let labelText: AttributedString = TextHighlighting.attributedString(
            item.label,
            matchPositions: matchPositions(item.matchRanges, in: item.label),
            baseFont: Typography.font(.emphasis, weight: .medium, design: .monospaced),
            matchFont: Typography.font(.emphasis, weight: .semibold, design: .monospaced),
            baseColor: labelBaseColor,
            matchColor: theme.popupKeyFg
        )
        let detailColor: Color = isSelected ? theme.popupSelFg.opacity(0.72) : theme.popupMutedFg
        let rowFill: Color = isSelected
            ? theme.popupSelBg.opacity(0.7)
            : (hoveredItemId == item.id ? theme.popupFg.opacity(0.06) : Color.clear)
        let selectionWord: String = isSelected ? "selected" : "available"
        let accessibilityVal: String = item.detail.isEmpty ? selectionWord : "\(selectionWord), \(item.detail)"
        let selectedTraits: AccessibilityTraits = isSelected ? .isSelected : []

        Button {
            activate(item, offeredContent: content)
        } label: {
            HStack(spacing: Spacing.sm) {
                // Kind indicator
                kindBadge(item.kind)

                // Label
                Text(labelText)
                    .lineLimit(1)

                Spacer(minLength: Spacing.sm)

                // Detail (type info)
                if !item.detail.isEmpty {
                    Text(item.detail)
                        .font(Typography.font(.body))
                        .foregroundStyle(detailColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, Spacing.md)
            .frame(height: itemHeight)
            .background(rowFill)
            .clipShape(RoundedRectangle(cornerRadius: Radius.md))
            .padding(.horizontal, Spacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .id(item.id)
        .onHover { isHovered in
            hoveredItemId = isHovered ? item.id : nil
        }
        .accessibilityIdentifier("completion-choice-\(content.presentationRevision)-\(item.id)")
        .accessibilityLabel(item.label)
        .accessibilityValue(accessibilityVal)
        .accessibilityAddTraits(selectedTraits)
        .accessibilityFocused($accessibilityFocus, equals: identity)
    }

    private var completionSelectionSignature: String? {
        guard let content = state.content,
              let item = content.items.first(where: { $0.id == content.effectiveSelectedItemID }) else { return nil }
        return "\(item.id):\(item.kind):\(item.label):\(item.detail)"
    }

    private func accessibilityIdentity(for item: CompletionItem, content: CompletionContent) -> CompletionAccessibilityIdentity {
        CompletionAccessibilityIdentity(
            presentationRevision: content.presentationRevision,
            anchorRow: content.anchorRow,
            anchorCol: content.anchorCol,
            id: item.id,
            kind: item.kind,
            label: item.label,
            detail: item.detail
        )
    }

    private func activate(_ offeredItem: CompletionItem, offeredContent: CompletionContent) {
        guard let currentContent = state.content,
              currentContent.anchorRow == offeredContent.anchorRow,
              currentContent.anchorCol == offeredContent.anchorCol,
              let currentItem = currentContent.items.first(where: { $0.id == offeredItem.id }),
              currentItem.kind == offeredItem.kind,
              currentItem.label == offeredItem.label,
              currentItem.detail == offeredItem.detail else { return }
        sendAction?(.select(generation: currentContent.generation, itemID: currentItem.id))
    }

    private func updateAccessibilityFocus() {
        guard let content = state.content,
              let item = content.items.first(where: { $0.id == content.effectiveSelectedItemID }) else {
            accessibilityFocus = nil
            return
        }
        accessibilityFocus = accessibilityIdentity(for: item, content: content)
    }

    private func matchPositions(_ ranges: [Wire.CompletionMatchRange], in text: String) -> Set<Int> {
        TextHighlighting.matchPositions(
            in: text,
            ranges: ranges.map { TextHighlighting.MatchRange(start: Int($0.start), length: Int($0.length)) },
            offsetUnit: .unicodeScalar
        )
    }

    @ViewBuilder
    private func kindBadge(_ kind: CompletionKind) -> some View {
        let (letter, color) = kindDisplay(kind)
        Text(letter)
            .font(Typography.font(.small, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .frame(width: 20, height: 20)
            .background(
                RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(color.opacity(0.15))
            )
    }

    /// Maps LSP completion kind to a display letter and theme-driven color.
    /// Colors use existing theme slots for consistency across light/dark themes.
    ///
    /// Semantic grouping:
    /// - `popupKeyFg` (blue): callable things (functions, methods)
    /// - `popupGroupFg` (purple): structural things (modules, keywords)
    /// - `gutterWarningFg` (yellow): data things (variables, structs, enums)
    /// - `statusbarAccentFg` (accent): reference things (fields, constants)
    /// - `gitAddedFg` (green): snippets
    private func kindDisplay(_ kind: CompletionKind) -> (String, Color) {
        switch kind {
        case .function: return ("ƒ", theme.popupKeyFg)
        case .method: return ("m", theme.popupKeyFg)
        case .variable: return ("v", theme.gutterWarningFg)
        case .field: return ("f", theme.statusbarAccentFg)
        case .module: return ("M", theme.popupGroupFg)
        case .keyword: return ("k", theme.popupGroupFg)
        case .snippet: return ("s", theme.gitAddedFg)
        case .constant: return ("c", theme.statusbarAccentFg)
        case .struct: return ("S", theme.gutterWarningFg)
        case .enum: return ("E", theme.gutterWarningFg)
        case .unknown: return ("·", theme.popupFg.opacity(0.5))
        }
    }
}

private struct CompletionAccessibilityIdentity: Hashable {
    let presentationRevision: UInt64
    let anchorRow: Int
    let anchorCol: Int
    let id: String
    let kind: CompletionKind
    let label: String
    let detail: String
}

private func completionPreviewState() -> CompletionState {
    let state = CompletionState()
    state.update(
        visible: true, anchorRow: 5, anchorCol: 10, selectedIndex: 1,
        rawItems: [
            Wire.CompletionItem(kind: 7, label: "defmodule", detail: "keyword"),
            Wire.CompletionItem(kind: 7, label: "defstruct", detail: "keyword"),
            Wire.CompletionItem(kind: 7, label: "defdelegate", detail: "keyword"),
            Wire.CompletionItem(kind: 2, label: "def", detail: "keyword"),
            Wire.CompletionItem(kind: 1, label: "Document", detail: "Minga.Buffer.Document"),
        ],
        documentation: [Wire.HoverLine(lineType: .text, segments: [Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "Defines a struct for the module.\n\nFields are given as a keyword list.")])]
    )
    return state
}

#Preview("Completion") {
    let theme = PreviewFixtures.theme()
    CompletionOverlay(state: completionPreviewState(), sendAction: { _ in })
        .frame(width: 400, height: 300)
        .background(theme.editorBg)
        .environment(\.themeColors, theme)
}
