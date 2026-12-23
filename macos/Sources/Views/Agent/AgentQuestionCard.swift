import AppKit
import MingaProtocol
import SwiftUI

/// Pointer intent, bound to the offer and step that drew the control.
nonisolated public struct AgentQuestionRequest: Equatable, Sendable {
    let offer: UInt64
    let step: UInt8
    let action: AgentQuestionOffer.Action
    let index: UInt8
}

/// The pinned clarification surface. No answer or focus state is stored here;
/// only the scroll geometry is a local presentation fact.
struct AgentQuestionCard: View {
    let question: AgentQuestionOffer
    let sendAction: ViewActionHandler<AgentQuestionRequest>?

    @Environment(\.themeColors) private var theme
    @State private var scrollGeometry = BodyGeometry()

    private struct BodyGeometry: Equatable {
        var contentHeight: CGFloat = 0
        var viewportHeight: CGFloat = 0
        var offset: CGFloat = 0

        var clippedAbove: Bool { offset > 1 }
        var clippedBelow: Bool { offset + viewportHeight < contentHeight - 1 }
    }

    private struct Highlight: Equatable {
        let step: UInt8
        let row: UInt8
        let focused: Bool
    }

    private var onSubmit: Bool { Int(question.step) == question.steps.count }
    private var selection: Color { theme.roleColor(.focus) }
    private var border: Color { theme.roleColor(.border) }
    private var needsYou: Color { theme.agentStatusNeedsYou }
    private var surface: Color { theme.roleColor(.surfaceBar) }
    private var highlighted: Highlight {
        Highlight(step: question.step, row: question.highlight, focused: question.focused)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            header
                .fixedSize(horizontal: false, vertical: true)
            if !onSubmit {
                questionBody
            }
            footer
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surface, in: RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: ConversationMetrics.cardRadius)
                .strokeBorder(
                    question.focused
                        ? needsYou.opacity(0.45)
                        : theme.agentTextFg.opacity(0.14)
                )
                .allowsHitTesting(false)
        }
        .background { Color.clear.anatomyPart("conversation.question").accessibilityHidden(true).allowsHitTesting(false) }
        .conversationColumn()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Minga asks")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "circle.inset.filled")
                        .accessibilityHidden(true)
                    Text("Minga asks")
                        .fontWeight(.semibold)
                }
                .foregroundStyle(needsYou)
                Text(onSubmit ? "· Submit" : "· \(question.steps[Int(question.step)].header)")
                    .foregroundStyle(theme.agentMutedFg)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if question.steps.count > 1 && !onSubmit {
                    Text("\(Int(question.step) + 1) of \(question.steps.count)")
                        .foregroundStyle(theme.agentSecondaryFg)
                        .fixedSize()
                }
            }
            .font(Typography.font(.body))
            if question.steps.count > 1 {
                TasksActionFlow(horizontalSpacing: Spacing.xs, verticalSpacing: Spacing.xs) {
                    ForEach(question.steps.indices, id: \.self) { index in
                        let step = question.steps[index]
                        stepButton(index, label: step.header, answered: step.answered)
                    }
                    stepButton(question.steps.count, label: "Submit", answered: nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background { Color.clear.anatomyPart("question.header").accessibilityHidden(true).allowsHitTesting(false) }
    }

    private func stepButton(_ index: Int, label: String, answered: Bool?) -> some View {
        Button {
            send(.step, index: UInt8(index))
        } label: {
            HStack(spacing: Spacing.xs) {
                if let answered {
                    Text(answered ? "✓" : "○")
                        .foregroundStyle(answered ? theme.roleColor(.done) : theme.agentMutedFg)
                }
                Text(label)
                    .foregroundStyle(theme.agentSecondaryFg)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(Typography.font(.body))
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.hairline)
            .background(
                Int(question.step) == index ? selection.opacity(question.focused ? 0.28 : 0.14) : theme.agentTextFg.opacity(0.06),
                in: RoundedRectangle(cornerRadius: Radius.sm)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.sm)
                    .strokeBorder(Int(question.step) == index ? selection.opacity(0.45) : theme.agentTextFg.opacity(0.12), lineWidth: Spacing.pixel)
            )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(sendAction == nil)
        .accessibilityLabel(label)
        .accessibilityValue(answered.map { $0 ? "Answered" : "Not answered" } ?? "Submit answers")
        .accessibilityAddTraits(Int(question.step) == index ? .isSelected : [])
        .help("Go to \(label) (Tab / ⇧Tab)")
    }

    private var questionBody: some View {
        ScrollViewReader { scroll in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(question.prompt)
                        .font(Typography.relative(to: ConversationMetrics.proseFontSize))
                        .foregroundStyle(theme.agentTextFg)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, Spacing.xs)
                        .anatomyPart("question.prompt", text: question.prompt, font: .title)
                    ForEach(question.options.indices, id: \.self) { index in
                        optionRow(question.options[index], index: index)
                            .id(index)
                    }
                    typedRow
                        .id(question.options.count)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, Spacing.xs)
                .modernOverlayScrollbars()
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.visible)
            .onScrollGeometryChange(for: BodyGeometry.self) { geometry in
                BodyGeometry(contentHeight: geometry.contentSize.height,
                             viewportHeight: geometry.visibleRect.height,
                             offset: geometry.visibleRect.minY)
            } action: { _, geometry in
                scrollGeometry = geometry
            }
            .onChange(of: highlighted, initial: true) { _, highlight in
                if highlight.focused { scroll.scrollTo(Int(highlight.row)) }
            }
            .onChange(of: scrollGeometry.viewportHeight) { _, _ in
                if question.focused { scroll.scrollTo(Int(question.highlight)) }
            }
            .onChange(of: scrollGeometry.contentHeight) { _, _ in
                if question.focused { scroll.scrollTo(Int(question.highlight)) }
            }
            .overlay(alignment: .top) {
                if scrollGeometry.clippedAbove { fade(fromTop: true) }
            }
            .overlay(alignment: .bottom) {
                if scrollGeometry.clippedBelow { fade(fromTop: false) }
            }
            .overlay(alignment: .trailing) {
                if scrollGeometry.clippedAbove || scrollGeometry.clippedBelow {
                    GeometryReader { geometry in
                        let ratio = min(1, geometry.size.height / scrollGeometry.contentHeight)
                        let thumbHeight = geometry.size.height * ratio
                        RoundedRectangle(cornerRadius: Radius.accent)
                            .fill(theme.agentMutedFg)
                            .frame(width: Spacing.hairline, height: thumbHeight)
                            .offset(y: min(max(0, scrollGeometry.offset) * ratio, geometry.size.height - thumbHeight))
                    }
                    .frame(width: Spacing.hairline)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
        }
        .frame(maxHeight: scrollGeometry.contentHeight > 0 ? scrollGeometry.contentHeight : .infinity)
        .background { Color.clear.anatomyPart("question.body").accessibilityHidden(true).allowsHitTesting(false) }
    }

    private func fade(fromTop: Bool) -> some View {
        LinearGradient(colors: [surface, surface.opacity(0)], startPoint: fromTop ? .top : .bottom,
                       endPoint: fromTop ? .bottom : .top)
            .frame(height: Spacing.xl)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    func optionRow(_ option: AgentQuestionOffer.Option, index: Int) -> some View {
        let isHighlighted: Bool = Int(question.highlight) == index
        let isFocusedSelection: Bool = isHighlighted && question.focused
        let checkIconName: String = option.checked ? "checkmark.square.fill" : "square"
        let checkIconColor: Color = option.checked ? selection : theme.agentMutedFg
        let valueParts: [String] = [
            option.recommended ? "Recommended" : "",
            question.multiSelect ? (option.checked ? "Checked" : "Unchecked") : ""
        ].filter { !$0.isEmpty }
        let accessibilityVal: String = valueParts.joined(separator: ", ")
        let helpVerb: String = question.multiSelect ? "Tick" : "Choose"
        let helpText: String = "\(helpVerb) \(option.label) (\(index + 1))"

        return Button {
            send(.choose, index: UInt8(index))
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                rowNumber(index)
                if question.multiSelect {
                    Image(systemName: checkIconName)
                        .font(Typography.font(.body))
                        .foregroundStyle(checkIconColor)
                        .frame(width: 18)
                        .accessibilityHidden(true)
                }
                optionLabelBlock(option)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.xs)
            .background { rowBackground(index) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(sendAction == nil)
        .accessibilityLabel(option.label)
        .accessibilityValue(accessibilityVal)
        .accessibilityHint(option.description)
        .accessibilityAddTraits(isFocusedSelection ? .isSelected : [])
        .help(helpText)
    }

    @ViewBuilder
    private func optionLabelBlock(_ option: AgentQuestionOffer.Option) -> some View {
        VStack(alignment: .leading, spacing: Spacing.hairline) {
            if option.recommended {
                // Keep the tag with the final word when the label wraps.
                let words = option.label.split(separator: " ", omittingEmptySubsequences: false)
                TasksActionFlow(horizontalSpacing: Spacing.xs, verticalSpacing: Spacing.hairline) {
                    ForEach(words.dropLast().indices, id: \.self) { word in
                        optionLabel(String(words[word]))
                    }
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        optionLabel(String(words.last ?? ""))
                        recommendedPill
                    }
                }
            } else {
                optionLabel(option.label)
            }
            if !option.description.isEmpty {
                Text(option.description)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.agentSecondaryFg)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func optionLabel(_ label: String) -> some View {
        Text(label)
            .font(Typography.relative(to: ConversationMetrics.questionOptionFontSize, weight: .semibold))
            .foregroundStyle(theme.agentTextFg)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var recommendedPill: some View {
        Text("Recommended")
            .font(Typography.font(.small, weight: .medium))
            .foregroundStyle(theme.roleColor(.done))
            .fixedSize()
    }

    private func rowNumber(_ index: Int) -> some View {
        Text("\(index + 1)")
            .font(Typography.font(.body, weight: .semibold, design: .monospaced))
            .foregroundStyle(question.focused && Int(question.highlight) == index ? selection : theme.roleColor(.minga))
            .frame(width: 18, alignment: .leading)
            .accessibilityHidden(true)
    }

    private func rowBackground(_ index: Int) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.md)
        let isHighlighted = Int(question.highlight) == index
        return shape
            .fill(isHighlighted ? selection.opacity(question.focused ? 0.16 : 0.08) : .clear)
            .overlay {
                if isHighlighted {
                    shape.strokeBorder(selection.opacity(question.focused ? 0.34 : 0.18), lineWidth: Spacing.pixel)
                }
            }
    }

    private var typedRow: some View {
        let index = question.options.count
        let isExpanded = question.editing || !question.typed.isEmpty
        return Button {
            send(.choose, index: UInt8(index))
        } label: {
            Group {
                if isExpanded {
                    HStack(alignment: .top, spacing: Spacing.xs) {
                        rowNumber(index)
                            .padding(.top, Spacing.xs)
                        if question.multiSelect {
                            Color.clear.frame(width: 18, height: 1)
                        }
                        QuestionAnswerText(text: question.typed, cursor: question.cursor,
                                           editing: question.focused && question.editing,
                                           textColor: theme.agentTextFg, placeholderColor: theme.agentMutedFg,
                                           caretColor: selection)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Spacing.xs)
                            .background(theme.editorBg, in: RoundedRectangle(cornerRadius: Radius.md))
                            .overlay {
                                RoundedRectangle(cornerRadius: Radius.md)
                                    .strokeBorder(question.focused && question.editing ? selection : theme.agentTextFg.opacity(0.14))
                            }
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        rowNumber(index)
                        if question.multiSelect {
                            Color.clear.frame(width: 18, height: 1)
                        }
                        Text("Type an answer…")
                            .font(Typography.relative(to: ConversationMetrics.questionOptionFontSize))
                            .foregroundStyle(theme.agentMutedFg)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.xs)
            .background { rowBackground(index) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(sendAction == nil)
        .accessibilityLabel("Type an answer")
        .accessibilityValue(question.typed)
        .help("Type an answer (i or \(index + 1))")
    }

    var footer: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Rectangle().fill(theme.agentTextFg.opacity(0.08)).frame(height: 1)
            TasksActionFlow(horizontalSpacing: Spacing.lg, verticalSpacing: Spacing.xs) {
                if question.editing {
                    hint("↩", "keep", .confirm)
                    hint("esc", "options", .later)
                } else if !onSubmit {
                    if !question.options.isEmpty {
                        hint(question.options.count == 1 ? "1" : "1–\(question.options.count)",
                             question.multiSelect ? "tick" : "choose", .choose, index: question.highlight)
                    }
                    hint("j", "↓", .nextRow)
                    hint("k", "↑", .previousRow)
                    if question.multiSelect {
                        hint("space", "tick", .choose, index: question.highlight)
                    }
                    hint("i", "type", .type)
                }
                if question.steps.count > 1 {
                    hint("Tab", "next", .step, index: UInt8((Int(question.step) + 1) % (question.steps.count + 1)))
                    hint("⇧Tab", "previous", .step, index: UInt8((Int(question.step) + question.steps.count) % (question.steps.count + 1)))
                }
                if !question.editing {
                    hint("n", "Don't answer", .decline)
                    hint("esc", "later", .later)
                }
                if !question.submitLabel.isEmpty {
                    Button {
                        send(question.steps.count > 1 ? .submit : .confirm)
                    } label: {
                        HStack(spacing: Spacing.xs) {
                            Text(question.steps.count > 1 ? "⌘↩" : "↩")
                                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                            Text(question.submitLabel)
                                .font(Typography.font(.small, weight: .semibold))
                        }
                        .padding(.horizontal, Spacing.md)
                        .padding(.vertical, Spacing.hairline)
                        .foregroundStyle(selection)
                        .background(selection.opacity(0.16), in: RoundedRectangle(cornerRadius: Radius.sm))
                        .overlay(RoundedRectangle(cornerRadius: Radius.sm).strokeBorder(selection.opacity(0.4), lineWidth: Spacing.pixel))
                        .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .disabled(sendAction == nil)
                    .accessibilityLabel(question.submitLabel)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background { Color.clear.anatomyPart("question.footer").accessibilityHidden(true).allowsHitTesting(false) }
    }

    private func hint(_ key: String, _ label: String, _ action: AgentQuestionOffer.Action, index: UInt8 = 0) -> some View {
        Button {
            send(action, index: index)
        } label: {
            HStack(spacing: Spacing.xs) {
                Text(key)
                    .font(Typography.font(.small, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.agentSecondaryFg)
                Text(label)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.agentMutedFg)
            }
            .padding(.vertical, Spacing.hairline)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(sendAction == nil)
        .accessibilityLabel("\(key) \(label)")
    }

    private func send(_ action: AgentQuestionOffer.Action, index: UInt8 = 0) {
        sendAction?(AgentQuestionRequest(offer: question.offer, step: question.step, action: action, index: index))
    }
}

/// A display-only text surface: the BEAM owns the draft and grapheme cursor.
/// TextKit wraps at the actual field width, and a local viewport follows the caret.
/// It never becomes a native text responder or creates a second editable draft.
private struct QuestionAnswerText: NSViewRepresentable {
    let text: String
    let cursor: UInt16
    let editing: Bool
    let textColor: Color
    let placeholderColor: Color
    let caretColor: Color

    func makeNSView(context: Context) -> QuestionAnswerTextView { QuestionAnswerTextView() }

    func updateNSView(_ view: QuestionAnswerTextView, context: Context) {
        view.update(text: text, cursor: editing ? Int(cursor) : nil,
                    textColor: NSColor(textColor), placeholderColor: NSColor(placeholderColor), caretColor: NSColor(caretColor))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: QuestionAnswerTextView, context: Context) -> CGSize? {
        view.fittingSize(width: proposal.width)
    }
}

final class QuestionAnswerTextView: NSView {
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer(size: .zero)
    private let font = NSFont.systemFont(ofSize: Typography.Step.emphasis.rawValue)
    private var cursor: Int?
    private var caretColor = NSColor.controlAccentColor
    private var renderedColor: NSColor?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        container.lineFragmentPadding = 0
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(text: String, cursor: Int?, textColor: NSColor, placeholderColor: NSColor, caretColor: NSColor) {
        let showPlaceholder = text.isEmpty && cursor == nil
        let displayed = showPlaceholder ? "Type an answer…" : text
        let color = showPlaceholder ? placeholderColor : textColor
        if storage.string != displayed || renderedColor != color {
            storage.setAttributedString(NSAttributedString(string: displayed, attributes: [
                .font: font, .foregroundColor: color
            ]))
            renderedColor = color
            invalidateIntrinsicContentSize()
        }
        self.cursor = cursor.map { text.prefix($0).utf16.count }
        self.caretColor = caretColor
        needsDisplay = true
    }

    private var lineHeight: CGFloat { ceil(layoutManager.defaultLineHeight(for: font)) }

    func fittingSize(width: CGFloat?) -> CGSize {
        let width = max(1, width.flatMap { $0.isFinite ? $0 : nil } ?? storage.size().width + 1)
        layout(at: width)
        let height = max(lineHeight, layoutManager.usedRect(for: container).maxY,
                         layoutManager.extraLineFragmentRect.maxY)
        return CGSize(width: width, height: min(ceil(height), lineHeight * 6))
    }

    private func layout(at width: CGFloat) {
        container.containerSize = CGSize(width: max(1, width - 1), height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
    }

    private func caretRect() -> CGRect? {
        guard let cursor else { return nil }
        if cursor < storage.length {
            let glyph = layoutManager.glyphIndexForCharacter(at: cursor)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let location = layoutManager.location(forGlyphAt: glyph)
            return CGRect(x: line.minX + location.x, y: line.minY, width: 1, height: line.height)
        }
        if layoutManager.extraLineFragmentTextContainer != nil {
            let line = layoutManager.extraLineFragmentUsedRect
            return CGRect(x: line.minX, y: line.minY, width: 1, height: lineHeight)
        }
        guard layoutManager.numberOfGlyphs > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: lineHeight)
        }
        let glyph = layoutManager.numberOfGlyphs - 1
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return CGRect(x: rect.maxX, y: line.minY, width: 1, height: line.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: bounds).addClip()
        defer { NSGraphicsContext.restoreGraphicsState() }
        layout(at: bounds.width)
        let caret = caretRect()
        let offset = max(0, (caret?.maxY ?? 0) - bounds.height)
        let origin = CGPoint(x: 0, y: -offset)
        let glyphs = layoutManager.glyphRange(for: container)
        layoutManager.drawGlyphs(forGlyphRange: glyphs, at: origin)
        if let caret {
            caretColor.setFill()
            NSBezierPath(rect: caret.offsetBy(dx: 0, dy: -offset)).fill()
        }
    }
}
