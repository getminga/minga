/// Shared native SwiftUI popover card view (`gui_popover_card`, `0xBC`) for hover, signature help, float popups, and extension panels.

import AppKit
import SwiftUI
import MingaProtocol

private struct PopoverPointerSurface: NSViewRepresentable {
    let state: PopoverCardState

    func makeNSView(context: Context) -> NSView {
        let view = RegionView()
        state.registerPointerSurface(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        state.registerPointerSurface(view)
    }

    private final class RegionView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Consumes pointer events over cards that set `occludePointer` without taking keyboard focus.
struct PopoverPointerShield: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { PointerShield() }
    func updateNSView(_ view: NSView, context: Context) {}

    final class PointerShield: NSView {
        override var acceptsFirstResponder: Bool { false }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard bounds.contains(local) else { return nil }
            let shape = CGPath(roundedRect: bounds, cornerWidth: Radius.lg, cornerHeight: Radius.lg, transform: nil)
            return shape.contains(local) ? self : nil
        }

        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {}
        override func rightMouseDown(with event: NSEvent) {}
        override func rightMouseDragged(with event: NSEvent) {}
        override func rightMouseUp(with event: NSEvent) {}
        override func otherMouseDown(with event: NSEvent) {}
        override func otherMouseDragged(with event: NSEvent) {}
        override func otherMouseUp(with event: NSEvent) {}
    }
}

public struct PopoverCardView: View {
    public enum Action: Equatable, Sendable {
        case trigger(surface: Wire.PopoverCardSurface, offer: UInt64, actionID: String, rowID: UInt64)
        /// Activates a footer control with the input it captured from its committed card.
        case triggerPayload(surface: Wire.PopoverCardSurface, offer: UInt64, actionID: String, payload: Wire.PopoverAction.Payload)
    }

    public init(
        card: Wire.PopoverCard,
        scrollState: PopoverCardState? = nil,
        maxWidth: CGFloat? = nil,
        maxHeight: CGFloat? = nil,
        sendAction: ViewActionHandler<Action>? = nil
    ) {
        self.card = card
        self.scrollState = scrollState
        self.explicitMaxWidth = maxWidth
        self.explicitMaxHeight = maxHeight
        self.sendAction = sendAction
    }

    /// Identifies the exact read-only popover document responder without changing native text editors.
    @_spi(FocusPolicy) public static func isNativeDocumentResponder(_ responder: NSResponder?) -> Bool {
        responder is PopoverCardDocumentTextView || responder is HoverDocumentTextView
    }

    public let card: Wire.PopoverCard
    public let scrollState: PopoverCardState?
    public let sendAction: ViewActionHandler<Action>?

    private let explicitMaxWidth: CGFloat?
    private let explicitMaxHeight: CGFloat?

    @Environment(\.themeColors) private var theme
    @Environment(\.anchoredOverlayContext) private var overlayContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.editorFocusPolicy) private var focusPolicy
    @AccessibilityFocusState(for: .voiceOver) private var accessibilityFocused: Bool
    @State private var focusedFooterIndex: Int?

    private var resolvedMaxWidth: CGFloat {
        if let explicitMaxWidth { return explicitMaxWidth }
        switch card.sizeHint {
        case .compact: return 360
        case .medium: return 480
        case .large: return 600
        }
    }

    private var resolvedMaxHeight: CGFloat {
        if let explicitMaxHeight { return explicitMaxHeight }
        switch card.extentKind {
        case .lines where card.extentValue > 0:
            return max(80, min(CGFloat(card.extentValue) * 18, 600))
        default:
            return card.surface == .hover ? 300 : 420
        }
    }

    private var hasCompactHideBlocks: Bool {
        card.blocks.contains { $0.flags.contains(.compactHide) }
    }

    private var hasDocumentScrollIndicators: Bool {
        (card.surface != .extensionPanel && card.focused) || card.scrollOffset > 0 || card.blocks.count > 12
    }

    private var cardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.lg)
        let shadowRadius: CGFloat = card.flags.contains(.noShadow) ? 0 : Radius.xl
        let shadowY: CGFloat = card.placement == .floating ? 4 : overlayContext.shadowYOffset
        return shape
            .fill(theme.popupBg)
            .shadow(color: card.flags.contains(.noShadow) ? .clear : theme.editorBg.opacity(0.55), radius: shadowRadius, y: shadowY)
    }

    private var borderColor: Color {
        if card.surface == .hover && card.focused {
            return theme.accent.opacity(0.8)
        }
        return theme.popupBorder.opacity(card.flags.contains(.noShadow) ? 0.6 : 0.5)
    }

    private var borderWidth: CGFloat {
        card.surface == .hover && card.focused ? 2 : 1
    }

    private var frameMaxHeight: CGFloat? {
        if card.placement == .dockBottom || card.placement == .dockRight {
            return .infinity
        }
        if let explicitMaxHeight {
            return explicitMaxHeight
        }
        if card.placement == .floating {
            return resolvedMaxHeight
        }
        return nil
    }

    public var body: some View {
        if card.isVisible {
            let content = Group {
                if hasCompactHideBlocks {
                    ViewThatFits(in: .vertical) {
                        cardStack(includeCompactHidden: true)
                        cardStack(includeCompactHidden: false)
                        compactFallbackLine
                    }
                } else {
                    cardStack(includeCompactHidden: true)
                }
            }
            .frame(maxWidth: card.placement == .dockBottom || card.placement == .dockRight ? .infinity : resolvedMaxWidth, alignment: .leading)
            .frame(maxHeight: frameMaxHeight, alignment: .topLeading)
            .clipped()
            .background(cardBackground)
            .background(alignment: .bottomTrailing) {
                if card.surface == .extensionPanel, let focusPolicy, let sendAction {
                    PopoverFooterKeyboardHost(
                        cardID: card.cardID, offer: card.offer, intents: footerIntents, focusPolicy: focusPolicy, sendAction: sendAction,
                        onFocusChange: { focusedFooterIndex = $0 }
                    )
                    .frame(width: 1, height: 1)
                    .accessibilityHidden(true)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: Radius.lg)
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            )
            .overlay {
                if card.flags.contains(.occludePointer) {
                    PopoverPointerShield()
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if let scrollState {
                    PopoverPointerSurface(state: scrollState)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(accessibilityTitle)
            .accessibilityIdentifier(accessibilityID)
            .accessibilityFocused($accessibilityFocused)
            .onChange(of: card.focused, initial: true) { _, focused in
                if (card.surface == .hover || card.surface == .floatPopup) && focused {
                    accessibilityFocused = true
                }
            }
            .transition(.opacity.animation(.easeIn(duration: reduceMotion ? 0 : 0.15)))

            if card.surface == .hover {
                content.anatomyPart("hover.panel")
            } else {
                content
            }
        }
    }

    private var accessibilityTitle: String {
        if !card.title.isEmpty { return card.title }
        switch card.surface {
        case .hover: return "Hover details"
        case .signatureHelp: return "Signature help"
        case .floatPopup: return "Popup"
        case .extensionPanel: return "Extension panel"
        case .mcpStatus: return "MCP Server"
        }
    }

    private var accessibilityID: String {
        switch card.surface {
        case .hover: return "editor-hover-details"
        case .signatureHelp: return "editor-signature-help"
        case .floatPopup: return "editor-float-popup"
        case .extensionPanel: return "extension-panel-\(card.cardID)"
        case .mcpStatus: return "mcp-status-popover"
        }
    }

    private var compactFallbackLine: some View {
        HStack(spacing: Spacing.sm) {
            if !card.subtitle.isEmpty {
                Text(card.subtitle)
                    .font(Typography.font(.emphasis, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.accent)
                    .lineLimit(1)
            } else {
                Text(card.title)
                    .font(Typography.font(.emphasis, design: .monospaced))
                    .foregroundStyle(theme.popupFg)
                    .lineLimit(1)
            }
            if hasCompactHideBlocks {
                Text("PgDn details")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.popupMutedFg)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.sm)
    }

    @ViewBuilder
    private func cardStack(includeCompactHidden: Bool) -> some View {
        let visibleBlocks = includeCompactHidden
            ? card.blocks
            : card.blocks.filter { !$0.flags.contains(.compactHide) }

        VStack(alignment: .leading, spacing: 0) {
            if !card.title.isEmpty || !card.subtitle.isEmpty || !card.badge.isEmpty {
                headerView
                if !visibleBlocks.isEmpty && card.surface == .floatPopup {
                    Divider()
                        .background(theme.popupBorder.opacity(0.3))
                }
            }

            if card.surface == .hover && card.focused {
                focusedHoverGuidance
            }

            if !visibleBlocks.isEmpty {
                bodyView(visibleBlocks)
            }

            if !includeCompactHidden && hasCompactHideBlocks {
                Text("PgDn details")
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.popupMutedFg)
                    .padding(.horizontal, Spacing.lg)
                    .padding(.bottom, Spacing.sm)
            }

            if !card.actions.isEmpty {
                if card.surface == .hover {
                    Divider()
                        .overlay(theme.popupBorder)
                        .padding(.horizontal, Spacing.lg)
                }
                footerActionsView
            }
        }
    }

    private var headerView: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                if !card.subtitle.isEmpty && card.surface == .signatureHelp {
                    Text(card.subtitle)
                        .font(Typography.font(.emphasis, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.accent)
                        .lineLimit(1)
                }
                if !card.title.isEmpty {
                    Text(card.title)
                        .font(Typography.font(.emphasis, weight: card.surface == .signatureHelp ? .regular : .semibold, design: .monospaced))
                        .foregroundStyle(theme.popupFg)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !card.subtitle.isEmpty && card.surface != .signatureHelp {
                    Text(card.subtitle)
                        .font(Typography.font(.caption))
                        .foregroundStyle(theme.popupMutedFg)
                }
            }
            if !card.badge.isEmpty {
                Spacer(minLength: 0)
                Text(card.badge)
                    .font(Typography.font(.body, design: .monospaced))
                    .foregroundStyle(theme.popupMutedFg)
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.top, Spacing.md)
        .padding(.bottom, Spacing.xs)
    }

    @ViewBuilder
    private func bodyView(_ blocks: [Wire.PopoverBlock]) -> some View {
        if card.flags.contains(.selectableText) && card.surface == .hover {
            let maxDocWidth = max(1, resolvedMaxWidth - 2 * Spacing.lg)

            ViewThatFits(in: .vertical) {
                PopoverCardSelectableDocument(
                    card: card,
                    blocks: blocks,
                    theme: theme,
                    maximumWidth: maxDocWidth,
                    sendAction: sendAction,
                    scrollState: nil
                )
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.md)
                .fixedSize(horizontal: false, vertical: true)
                ScrollView(.vertical, showsIndicators: hasDocumentScrollIndicators) {
                    PopoverCardSelectableDocument(
                        card: card,
                        blocks: blocks,
                        theme: theme,
                        maximumWidth: maxDocWidth,
                        sendAction: sendAction,
                        scrollState: scrollState
                    )
                    .padding(.horizontal, Spacing.lg)
                    .padding(.vertical, Spacing.md)
                    .modernOverlayScrollbars()
                }
                .mask {
                    VStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [theme.popupBg, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: Spacing.md)
                    }
                }
            }
            .anatomyPart("hover.document")
        } else {
            ScrollView(.vertical, showsIndicators: card.surface == .floatPopup || blocks.count > 12) {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        blockView(block)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.md)
                .modernOverlayScrollbars()
            }
        }
    }

    private var footerIntents: [Action?] {
        card.actions.map { action in
            guard !action.actionID.isEmpty else { return nil }
            if let payload = action.payload {
                return .triggerPayload(surface: card.surface, offer: card.offer, actionID: action.actionID, payload: payload)
            }
            return .trigger(surface: card.surface, offer: card.offer, actionID: action.actionID, rowID: 0)
        }
    }

    private var footerActionsView: some View {
        let intents = footerIntents
        return HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            Spacer(minLength: 0)
            ForEach(Array(card.actions.enumerated()), id: \.offset) { index, action in
                let intent = intents[index]
                PopoverFooterAction(
                    action: action,
                    surface: card.surface,
                    theme: theme,
                    keyboardFocused: focusedFooterIndex == index,
                    onTrigger: {
                        guard let intent else { return }
                        sendAction?(intent)
                    }
                )
            }
            // A new panel offer replaces its controls even if the footer positions and labels match.
            .id(card.surface == .extensionPanel ? card.offer : 0)
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.top, Spacing.sm)
        .padding(.bottom, Spacing.md)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var cardHasLinks: Bool {
        card.blocks.contains { block in block.spans.contains { $0.linkID > 0 } }
    }

    private var focusedHoverGuidance: some View {
        Text(cardHasLinks ? "Focused · j/k scroll · Tab/↩ link" : "Focused · j/k scroll")
            .font(Typography.font(.body))
            .foregroundStyle(theme.popupMutedFg)
            .padding(.horizontal, Spacing.lg)
            .padding(.top, Spacing.md)
    }

    @ViewBuilder
    private func blockView(_ block: Wire.PopoverBlock) -> some View {
        let selectable = card.flags.contains(.selectableText)
        switch block.kind {
        case .rule:
            Rectangle()
                .fill(theme.popupBorder.opacity(0.4))
                .frame(height: Spacing.pixel)
                .padding(.vertical, Spacing.xs)

        case .codeHeader:
            Text(block.label)
                .font(Typography.font(.caption, design: .monospaced))
                .foregroundStyle(theme.popupMutedFg)

        case .code:
            let codeBlock = inlineTextView(block, defaultMono: true)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(theme.editorBg.opacity(0.45))
                )
            if selectable {
                codeBlock.textSelection(.enabled)
            } else {
                codeBlock
            }

        case .heading:
            inlineTextView(block, defaultMono: false)
                .font(Typography.font(block.level <= 1 ? .heading : .title, weight: .bold))

        case .blockquote:
            HStack(spacing: Spacing.md) {
                Rectangle()
                    .fill(theme.popupBorder.opacity(0.5))
                    .frame(width: 3)
                inlineTextView(block, defaultMono: false)
                    .foregroundStyle(theme.popupMutedFg)
            }

        case .listItem:
            HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                Text(block.label.isEmpty ? "•" : block.label)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.popupMutedFg)
                inlineTextView(block, defaultMono: false)
            }

        case .keyValue:
            HStack(spacing: Spacing.md) {
                Text(block.label)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.popupMutedFg)
                Spacer(minLength: 0)
                inlineTextView(block, defaultMono: true)
            }

        case .tableHeader, .tableRow:
            HStack(spacing: Spacing.sm) {
                ForEach(Array(block.cells.enumerated()), id: \.offset) { _, cell in
                    Text(cell)
                        .font(Typography.font(.body, weight: block.kind == .tableHeader ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(theme.popupFg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.vertical, Spacing.hairline)
            .background(
                block.flags.contains(.selected)
                    ? RoundedRectangle(cornerRadius: Radius.sm).fill(theme.accent.opacity(0.16))
                    : nil
            )

        case .progress:
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack {
                    Text(block.label)
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.popupFg)
                    Spacer(minLength: 0)
                    if !block.text.isEmpty {
                        Text(block.text)
                            .font(Typography.font(.caption, design: .monospaced))
                            .foregroundStyle(theme.popupMutedFg)
                    }
                }
                ProgressView(value: min(Double(block.value) / 10_000.0, 1.0))
                    .tint(theme.accent)
            }

        case .treeRow:
            HStack(spacing: Spacing.xs) {
                if block.flags.contains(.expandable) {
                    Image(systemName: block.flags.contains(.expanded) ? "chevron.down" : "chevron.right")
                        .font(Typography.font(.micro))
                        .foregroundStyle(theme.popupMutedFg)
                }
                Text(block.label.isEmpty ? block.text : block.label)
                    .font(Typography.font(.emphasis, design: .monospaced))
                    .foregroundStyle(theme.popupFg)
            }
            .padding(.leading, CGFloat(block.level) * Spacing.xl)

        case .empty:
            VStack(alignment: .leading, spacing: Spacing.hairline) {
                if !block.label.isEmpty {
                    Text(block.label)
                        .font(Typography.font(.body, weight: .semibold))
                        .foregroundStyle(theme.popupFg)
                }
                if !block.text.isEmpty {
                    Text(block.text)
                        .font(Typography.font(.body))
                        .foregroundStyle(theme.popupMutedFg)
                }
            }

        case .paragraph:
            let content = inlineTextView(block, defaultMono: card.surface == .floatPopup || card.surface == .extensionPanel)
            if selectable {
                content.textSelection(.enabled)
            } else {
                content
            }
        }
    }

    private func inlineTextView(_ block: Wire.PopoverBlock, defaultMono: Bool) -> some View {
        if block.spans.isEmpty {
            let text = block.text.isEmpty && card.surface == .floatPopup ? " " : block.text
            return Text(text)
                .font(Typography.font(.body, design: defaultMono ? .monospaced : .default))
                .foregroundStyle(popoverToneColor(block.tone, theme: theme))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        let selectedLinkIDs = Set(block.spans.compactMap { $0.linkID > 0 && $0.flags.contains(.selectedLink) ? $0.linkID : nil })
        var combined = AttributedString()
        for span in block.spans {
            var part = AttributedString(span.text)
            part.foregroundColor = popoverToneColor(span.tone, theme: theme)
            let isMono = defaultMono || span.flags.contains(.monospace)
            let isBold = span.flags.contains(.bold)
            let isSelected = span.linkID > 0 && (span.flags.contains(.selectedLink) || selectedLinkIDs.contains(span.linkID))
            part.font = Typography.font(.body, weight: (isBold || isSelected) ? .semibold : .regular, design: isMono ? .monospaced : .default)
            if span.flags.contains(.underline) || span.linkID > 0 {
                part.underlineStyle = .single
            }
            if isSelected {
                part.backgroundColor = theme.accent.opacity(0.22)
            }
            combined.append(part)
        }
        return Text(combined)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Maps a semantic or syntax `Wire.PopoverTone` to the active theme's color.
public func popoverToneColor(_ tone: Wire.PopoverTone, theme: ThemeColors) -> Color {
    switch tone {
    case .none: return theme.popupFg
    case .accent: return theme.accent
    case .muted: return theme.popupMutedFg
    case .error: return theme.gutterErrorFg
    case .warning: return theme.gutterWarningFg
    case .info: return theme.gutterInfoFg
    case .hint: return theme.gutterHintFg
    case .done: return theme.agentStatusDone
    case .minga: return theme.roleColor(.minga)
    case .syntaxKeyword: return theme.roleColor(.minga)
    case .syntaxFunction: return theme.roleColor(.info)
    case .syntaxType: return theme.roleColor(.warning)
    case .syntaxString: return theme.roleColor(.done)
    case .syntaxNumber: return theme.roleColor(.needsYou)
    case .syntaxComment: return theme.popupMutedFg
    case .syntaxOperator: return theme.popupFg
    case .syntaxConstant: return theme.roleColor(.needsYou)
    case .syntaxVariable: return theme.popupFg
    case .syntaxPunctuation: return theme.popupMutedFg
    case .syntaxAttribute: return theme.roleColor(.waiting)
    case .syntaxModule: return theme.roleColor(.group)
    }
}

private struct PopoverFooterAction: View {
    let action: Wire.PopoverAction
    let surface: Wire.PopoverCardSurface
    let theme: ThemeColors
    let keyboardFocused: Bool
    let onTrigger: () -> Void

    @State private var isHovered = false

    private var partName: String {
        if action.actionID.isEmpty { return "popover.disabledAction" }
        guard surface == .hover else { return "popover.\(action.actionID)Action" }
        switch action.actionID {
        case "actions": return "hover.actions"
        default: return "hover.\(action.actionID)Action"
        }
    }

    var body: some View {
        let enabled = !action.actionID.isEmpty
        let foreground = enabled
            ? popoverToneColor(action.tone == .none ? .accent : action.tone, theme: theme)
            : theme.popupFg
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Button(action: onTrigger) {
                Text(action.label)
                    .font(Typography.font(.body))
                    .foregroundStyle(foreground)
                    .anatomyPart(partName, text: action.label, font: .body)
                    .padding(.horizontal, Spacing.xs)
                    .padding(.vertical, Spacing.hairline)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.sm)
                            .fill(theme.accent.opacity(isHovered ? 0.14 : 0))
                    )
                    .overlay {
                        if keyboardFocused {
                            RoundedRectangle(cornerRadius: Radius.sm)
                                .strokeBorder(theme.accent, lineWidth: Spacing.pixel)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .onHover { isHovered = enabled && $0 }
            .pointingHandCursor(isEnabled: enabled)
            .accessibilityLabel(action.accessibilityLabel.isEmpty ? action.label : action.accessibilityLabel)
            if !action.key.isEmpty {
                Text(action.key)
                    .font(Typography.font(.body, design: .monospaced))
                    .foregroundStyle(theme.popupMutedFg)
                    .anatomyPart("\(partName)Key", text: action.key, font: .body, monospaced: true)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct PopoverFooterKeyboardHost: NSViewRepresentable {
    let cardID: UInt64
    let offer: UInt64
    let intents: [PopoverCardView.Action?]
    let focusPolicy: any EditorFocusControlling
    let sendAction: ViewActionHandler<PopoverCardView.Action>
    let onFocusChange: @MainActor (Int?) -> Void

    func makeNSView(context: Context) -> PopoverFooterKeyboardResponder {
        let responder = PopoverFooterKeyboardResponder()
        updateNSView(responder, context: context)
        return responder
    }

    func updateNSView(_ responder: PopoverFooterKeyboardResponder, context: Context) {
        responder.configure(cardID: cardID, offer: offer, intents: intents, focusPolicy: focusPolicy, sendAction: sendAction, onFocusChange: onFocusChange)
    }

    static func dismantleNSView(_ responder: PopoverFooterKeyboardResponder, coordinator: ()) {
        responder.unregisterFromPolicy()
    }
}

@MainActor
final class PopoverFooterKeyboardResponder: NSView, NativePanelFocusResponder {
    private weak var focusPolicy: (any EditorFocusControlling)?
    private var kind: NativePanelFocusKind = .extensionPanel(cardID: 0)
    private var offer: UInt64 = 0
    private var intents: [PopoverCardView.Action?] = []
    private var focusedIndex: Int?
    private var sendAction: ViewActionHandler<PopoverCardView.Action>?
    private var onFocusChange: (@MainActor (Int?) -> Void)?

    override var acceptsFirstResponder: Bool { hasFocusableControls }
    var hasFocusableControls: Bool { intents.contains { $0 != nil } }
    var extensionCardFocusOffer: UInt64? { hasFocusableControls && offer != 0 ? offer : nil }

    func configure(
        cardID: UInt64,
        offer: UInt64,
        intents: [PopoverCardView.Action?],
        focusPolicy: any EditorFocusControlling,
        sendAction: @escaping ViewActionHandler<PopoverCardView.Action>,
        onFocusChange: @escaping @MainActor (Int?) -> Void
    ) {
        let kind = NativePanelFocusKind.extensionPanel(cardID: cardID)
        if self.kind != kind || self.focusPolicy !== focusPolicy || !intents.contains(where: { $0 != nil }) {
            unregisterFromPolicy()
        }
        self.kind = kind
        self.offer = offer
        self.intents = intents
        self.focusPolicy = focusPolicy
        self.sendAction = sendAction
        self.onFocusChange = onFocusChange
        if window != nil, hasFocusableControls {
            focusPolicy.registerNativePanel(self, kind: kind)
            if let focusedIndex, !intents.indices.contains(focusedIndex) || intents[focusedIndex] == nil {
                enterPanelFocus(fromEnd: false)
            }
        }
    }

    func unregisterFromPolicy() {
        focusPolicy?.unregisterNativePanel(self, kind: kind)
        exitPanelFocus()
    }

    func enterPanelFocus(fromEnd: Bool) {
        let index = fromEnd ? intents.lastIndex { $0 != nil } : intents.firstIndex { $0 != nil }
        setFocus(index)
        _ = scrollToVisible(bounds)
    }

    func exitPanelFocus() {
        setFocus(nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, hasFocusableControls {
            focusPolicy?.registerNativePanel(self, kind: kind)
        } else {
            unregisterFromPolicy()
        }
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.shift, .command, .control, .option])
        if mods.subtracting(.shift).isEmpty {
            switch event.keyCode {
            case 97:
                if focusPolicy?.cycleNativePanelFocus(reverse: mods.contains(.shift)) == true { return }
            case 53 where mods.isEmpty:
                if focusPolicy?.routeExtensionCardKey(event, from: self) == true { return }
            case 48:
                moveFocus(reverse: mods.contains(.shift))
                return
            case 123, 126:
                moveFocus(reverse: true)
                return
            case 124, 125:
                moveFocus(reverse: false)
                return
            case 36 where mods.isEmpty, 76 where mods.isEmpty:
                if !event.isARepeat, let focusedIndex, let intent = intents[focusedIndex] {
                    sendAction?(intent)
                }
                return
            default: break
            }
        }
        if focusPolicy?.routeExtensionCardKey(event, from: self) != true { super.keyDown(with: event) }
    }

    override func keyUp(with event: NSEvent) {
        if focusPolicy?.routeExtensionCardKey(event, from: self) != true { super.keyUp(with: event) }
    }

    private func moveFocus(reverse: Bool) {
        let enabled = intents.indices.filter { intents[$0] != nil }
        guard let focusedIndex, let index = enabled.firstIndex(of: focusedIndex) else {
            enterPanelFocus(fromEnd: reverse)
            return
        }
        let step = reverse ? enabled.count - 1 : 1
        setFocus(enabled[(index + step) % enabled.count])
    }

    private func setFocus(_ index: Int?) {
        guard focusedIndex != index else { return }
        focusedIndex = index
        onFocusChange?(index)
    }
}

/// AppKit read-only selectable text view for hover popover cards, preserving selection, links, grouped `selected_link`, and keyboard scrolling.
struct PopoverCardSelectableDocument: NSViewRepresentable {
    let card: Wire.PopoverCard
    let blocks: [Wire.PopoverBlock]
    let theme: ThemeColors
    let maximumWidth: CGFloat
    let sendAction: ViewActionHandler<PopoverCardView.Action>?
    let scrollState: PopoverCardState?

    @Environment(\.editorFocusPolicy) private var focusPolicy

    func makeNSView(context: Context) -> PopoverCardDocumentTextView {
        let view = PopoverCardDocumentTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = card.flags.contains(.selectableText)
        view.isRichText = true
        view.drawsBackground = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.setAccessibilityIdentifier("editor-hover-document")
        view.delegate = view
        return view
    }

    func updateNSView(_ view: PopoverCardDocumentTextView, context: Context) {
        let foreground = NSColor(theme.popupFg)
        view.focusPolicy = focusPolicy
        view.sendAction = sendAction
        view.surface = card.surface
        view.markerColor = NSColor(theme.popupBorder)
        view.linkTextAttributes = [.foregroundColor: foreground, .underlineStyle: NSUnderlineStyle.single.rawValue]
        let built = buildDocument(foreground: foreground)
        view.fillsAvailableWidth = built.hasRule
        view.install(built.text, offerID: card.offer, selectedLinkID: built.selectedLinkID, anchorRange: built.anchorRange)
        scrollState?.registerScrollingDocument(view, offerID: card.offer)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: PopoverCardDocumentTextView, context: Context) -> CGSize? {
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        func measure(width: CGFloat) -> CGRect {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            return layout.usedRect(for: container)
        }
        let limit = max(1, min(proposal.width ?? maximumWidth, maximumWidth))
        let available = measure(width: limit)
        let width = view.fillsAvailableWidth ? limit : max(1, min(limit, ceil(available.maxX)))
        let height = width == limit ? available.height : measure(width: width).height
        return CGSize(width: width, height: ceil(height))
    }

    static func dismantleNSView(_ view: PopoverCardDocumentTextView, coordinator: ()) {
        view.focusPolicy?.nativeTextEditingDidEnd()
    }

    func buildDocument(foreground: NSColor) -> (text: NSAttributedString, selectedLinkID: UInt64?, hasRule: Bool, anchorRange: NSRange?) {
        let value = NSMutableAttributedString(string: "")
        var selectedLinkID: UInt64?
        var hasRule = false
        var anchorRange: NSRange?

        for block in blocks {
            for span in block.spans where span.linkID > 0 && span.flags.contains(.selectedLink) {
                selectedLinkID = span.linkID
            }
        }

        for index in blocks.indices {
            let block = blocks[index]
            let start = value.length
            if block.kind == .codeHeader {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular),
                    .foregroundColor: NSColor(theme.popupMutedFg),
                ]
                value.append(NSAttributedString(string: block.label, attributes: attrs))
            } else if block.kind != .empty && block.kind != .rule {
                if block.spans.isEmpty {
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: blockFont(block, span: nil),
                        .foregroundColor: NSColor(popoverToneColor(block.tone, theme: theme)),
                    ]
                    value.append(NSAttributedString(string: block.text, attributes: attrs))
                } else {
                    for span in block.spans {
                        var attrs: [NSAttributedString.Key: Any] = [
                            .font: blockFont(block, span: span),
                            .foregroundColor: NSColor(popoverToneColor(span.tone, theme: theme)),
                        ]
                        if span.flags.contains(.underline) {
                            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                        }
                        if span.linkID > 0,
                           let link = URL(string: "minga-popover://\(card.surface.rawValue)/\(card.offer)/\(span.linkID)") {
                            attrs[.link] = link
                            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                            if span.linkID == selectedLinkID {
                                attrs[.backgroundColor] = NSColor(theme.accent.opacity(0.22))
                            }
                        }
                        value.append(NSAttributedString(string: span.text, attributes: attrs))
                    }
                }
            }

            if blocks.index(after: index) < blocks.endIndex || block.kind == .rule || block.kind == .empty {
                value.append(NSAttributedString(string: "\n", attributes: [.font: blockFont(block, span: nil)]))
            }
            let range = NSRange(location: start, length: value.length - start)
            if card.scrollOffset > 0, index == Int(card.scrollOffset) {
                anchorRange = NSRange(location: start, length: min(1, range.length))
            }
            guard range.length > 0 else { continue }
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = Spacing.hairline
            switch block.kind {
            case .empty:
                paragraph.minimumLineHeight = Spacing.sm
                paragraph.maximumLineHeight = Spacing.sm
            case .rule:
                hasRule = true
                paragraph.minimumLineHeight = 2 * Spacing.xs + 1
                paragraph.maximumLineHeight = paragraph.minimumLineHeight
                value.addAttribute(.popoverRule, value: true, range: range)
            case .blockquote:
                paragraph.firstLineHeadIndent = Spacing.md + 3
                paragraph.headIndent = paragraph.firstLineHeadIndent
                value.addAttribute(.popoverQuote, value: true, range: range)
            case .code, .codeHeader:
                paragraph.firstLineHeadIndent = Spacing.md
                paragraph.headIndent = Spacing.md
            default:
                break
            }
            value.addAttribute(.paragraphStyle, value: paragraph, range: range)
        }
        return (value, selectedLinkID, hasRule, anchorRange)
    }

    private func blockFont(_ block: Wire.PopoverBlock, span: Wire.PopoverSpan?) -> NSFont {
        let isSelected = span.map { $0.linkID > 0 && $0.flags.contains(.selectedLink) } ?? false
        if block.kind == .heading {
            let size = block.level <= 1 ? Typography.Step.heading.rawValue : Typography.Step.title.rawValue
            return NSFont.systemFont(ofSize: size, weight: .bold)
        }
        let mono = block.kind == .code || block.kind == .codeHeader || (span?.flags.contains(.monospace) ?? false)
        let bold = isSelected || (span?.flags.contains(.bold) ?? false)
        let italic = span?.flags.contains(.italic) ?? false
        if mono {
            let base = NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: bold ? .semibold : .regular)
            return italic ? NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask) : base
        }
        let base = NSFont.systemFont(ofSize: Typography.Step.emphasis.rawValue, weight: bold ? .semibold : .regular)
        return italic ? NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask) : base
    }
}

private extension NSAttributedString.Key {
    static let popoverQuote = Self("MingaPopoverQuote")
    static let popoverRule = Self("MingaPopoverRule")
}

/// Native read-only selection responder for popover cards.
final class PopoverCardDocumentTextView: NSTextView, NSTextViewDelegate {
    private var offerID: UInt64?
    private var selectedLinkID: UInt64?
    private var anchorRange: NSRange?
    var surface: Wire.PopoverCardSurface = .hover
    weak var focusPolicy: (any EditorFocusControlling)?
    var sendAction: ViewActionHandler<PopoverCardView.Action>?
    var markerColor: NSColor = .secondaryLabelColor
    var fillsAvailableWidth = false

    func install(_ document: NSAttributedString, offerID: UInt64?, selectedLinkID: UInt64? = nil, anchorRange: NSRange? = nil) {
        guard let storage = textStorage else { return }
        let sameText = storage.string.utf16.elementsEqual(document.string.utf16)
        let selection = self.offerID == offerID && sameText ? selectedRange() : NSRange(location: 0, length: 0)
        let documentChanged = !sameText || !storage.isEqual(to: document)
        let anchorChanged = self.offerID != offerID || self.anchorRange != anchorRange || !sameText
        if documentChanged { storage.setAttributedString(document) }
        if selectedRange() != selection { setSelectedRange(selection) }
        self.offerID = offerID
        let linkChanged = self.selectedLinkID != selectedLinkID
        self.selectedLinkID = selectedLinkID
        self.anchorRange = anchorRange
        if linkChanged || (documentChanged && selectedLinkID != nil) { publishLinkSelection() }
        if selectedLinkID == nil, anchorChanged, let anchorRange { scrollRangeToVisible(anchorRange) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if selectedLinkID != nil {
            publishLinkSelection()
        } else if let anchorRange {
            scrollRangeToVisible(anchorRange)
        }
    }

    private func publishLinkSelection() {
        guard window != nil else { return }
        let selectedURL = selectedLinkID.flatMap { id in
            offerID.flatMap { URL(string: "minga-popover://\(surface.rawValue)/\($0)/\(id)") }
        }
        if let selectedURL, let storage = textStorage {
            storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
                if value as? URL == selectedURL {
                    self.scrollRangeToVisible(NSRange(location: range.location, length: min(1, range.length)))
                    stop.pointee = true
                }
            }
        }
        var selectedChildren: [NSAccessibilityElement] = []
        for case let child as NSAccessibilityElement in accessibilityChildren() ?? [] where child.accessibilityRole() == .link {
            let selected = selectedURL != nil && child.accessibilityURL() == selectedURL
            if child.isAccessibilitySelected() != selected { child.setAccessibilitySelected(selected) }
            if selected { selectedChildren.append(child) }
        }
        setAccessibilitySelectedChildren(selectedChildren.isEmpty ? nil : selectedChildren)
        NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, url.scheme == "minga-popover",
              let offer = offerID else { return true }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 2,
              let urlOffer = UInt64(parts[0]), urlOffer == offer,
              let linkID = UInt64(parts[1]), linkID > 0 else { return true }
        sendAction?(.trigger(surface: surface, offer: offer, actionID: "link", rowID: linkID))
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.shift) {
            switch event.specialKey {
            case .leftArrow, .rightArrow, .upArrow, .downArrow:
                super.keyDown(with: event)
                return
            default:
                break
            }
        }
        if focusPolicy?.routeHoverSelectionKey(event, from: self) != true {
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if focusPolicy?.routeHoverSelectionKey(event, from: self) != true {
            super.keyUp(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if focusPolicy?.routeHoverSelectionKey(event, from: self) != true {
            super.flagsChanged(with: event)
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let storage = textStorage, let layout = layoutManager, let container = textContainer else { return }
        let glyphs = layout.glyphRange(forBoundingRect: rect, in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let text = storage.string as NSString
        var index = characters.location
        while index < NSMaxRange(characters) {
            let paragraph = text.paragraphRange(for: NSRange(location: index, length: 0))
            index = NSMaxRange(paragraph)
            let quote = storage.attribute(.popoverQuote, at: paragraph.location, effectiveRange: nil) != nil
            let rule = storage.attribute(.popoverRule, at: paragraph.location, effectiveRange: nil) != nil
            guard quote || rule else { continue }
            let glyphs = layout.glyphRange(forCharacterRange: paragraph, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            if quote {
                let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
                markerColor.withAlphaComponent(0.5).setFill()
                NSRect(x: 0, y: bounds.minY, width: 3, height: bounds.height).fill()
            } else {
                let bounds = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
                markerColor.withAlphaComponent(0.3).setFill()
                NSRect(x: 0, y: bounds.midY, width: self.bounds.width, height: 1).fill()
            }
        }
    }
}
