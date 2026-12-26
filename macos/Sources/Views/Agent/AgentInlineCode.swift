import SwiftUI

/// Marks an inline code run so `InlineCodePillTextRenderer` draws a rounded, padded pill behind it.
struct InlineCodePillAttribute: TextAttribute {
    let bgColor: Color?
    var extraTrailingGap: CGFloat = 0
}

/// Draws rounded, subtly bordered pills behind runs tagged with `InlineCodePillAttribute`.
/// Leaves the underlying string and copy-paste selection completely untouched.
struct InlineCodePillTextRenderer: TextRenderer {
    let fillColor: Color
    let borderColor: Color

    static let horizontalPad: CGFloat = 5.0
    static let verticalPad: CGFloat = 1.5

    // Keep horizontal displayPadding at zero: non-zero leading/trailing insets expand SwiftUI's Text wrapping width past the proposed container width and clip trailing words.
    var displayPadding: EdgeInsets {
        EdgeInsets(top: Self.verticalPad + 0.5, leading: 0, bottom: Self.verticalPad + 0.5, trailing: 0)
    }

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        for line in layout {
            var pillRect: CGRect?
            var pillFill: Color?
            var trailingGap: CGFloat = 0

            func flushPill() {
                guard let rect = pillRect else { return }
                let minX = max(0.5, rect.minX - Self.horizontalPad)
                let maxX = rect.maxX - trailingGap
                let padded = CGRect(
                    x: minX,
                    y: rect.minY - Self.verticalPad,
                    width: max(0, maxX - minX),
                    height: rect.height + Self.verticalPad * 2.0
                )
                let path = Path(roundedRect: padded, cornerRadius: Radius.sm)
                ctx.fill(path, with: .color(pillFill ?? fillColor))
                ctx.stroke(path, with: .color(borderColor), lineWidth: 0.75)
                pillRect = nil
                pillFill = nil
                trailingGap = 0
            }

            for run in line {
                if let attr = run[InlineCodePillAttribute.self] {
                    let bounds = run.typographicBounds.rect
                    let runFill = attr.bgColor ?? fillColor
                    if let current = pillRect {
                        pillRect = current.union(bounds)
                    } else {
                        pillRect = bounds
                        pillFill = runFill
                    }
                    trailingGap = attr.extraTrailingGap
                } else {
                    flushPill()
                }
            }
            flushPill()

            for run in line {
                ctx.draw(run)
            }
        }
    }
}

/// Applies typographic kern around inline code runs so pills have real horizontal breathing room without altering copy-paste text.
enum InlineCodeSpacing {
    static func applyingKern(_ attr: inout AttributedString, beforeCode: Bool = false, trailingKern: CGFloat = 0) {
        guard let lastIdx = attr.characters.indices.last else { return }
        let kernValue = trailingKern > 0 ? trailingKern : (beforeCode ? InlineCodePillTextRenderer.horizontalPad : 0)
        guard kernValue > 0 else { return }
        attr[lastIdx..<attr.endIndex].kern = kernValue
    }

    static func startsWithNonWhitespace(_ text: String) -> Bool {
        guard let first = text.first else { return false }
        return !first.isWhitespace
    }
}

/// Parses inline `` `code` `` spans inside plain user prompts and queue previews into styled monospaced runs.
enum AgentInlineCode {
    /// Builds a SwiftUI `Text` with inline `` `backtick` `` spans tagged for `InlineCodePillTextRenderer`.
    static func text(
        _ text: String,
        step: Typography.Step,
        weight: Font.Weight = .regular,
        color: Color,
        theme: ThemeColors
    ) -> Text {
        Self.text(text, fontSize: step.rawValue, weight: weight, color: color, theme: theme)
    }

    static func text(
        _ text: String,
        fontSize: CGFloat,
        weight: Font.Weight = .regular,
        color: Color,
        theme: ThemeColors
    ) -> Text {
        let baseFont = Typography.relative(to: fontSize, weight: weight)
        let codeFont = Typography.relative(to: fontSize, scale: ConversationMetrics.inlineCodeScale, weight: weight, design: .monospaced)

        var pieces: [Text] = []
        var cursor = text.startIndex
        var plainStart = cursor

        while cursor < text.endIndex {
            guard text[cursor] == "`" else {
                cursor = text.index(after: cursor)
                continue
            }

            let afterOpen = text.index(after: cursor)
            if let close = closingBacktick(in: text, from: afterOpen) {
                if plainStart < cursor {
                    var plain = plainRun(String(text[plainStart..<cursor]), font: baseFont, color: color)
                    InlineCodeSpacing.applyingKern(&plain, beforeCode: true)
                    pieces.append(Text(plain))
                }
                let codeText = String(text[afterOpen..<close])
                let afterClose = text.index(after: close)
                let nextText = afterClose < text.endIndex ? String(text[afterClose...]) : ""
                let tightFollow = InlineCodeSpacing.startsWithNonWhitespace(nextText)
                let extraGap: CGFloat = tightFollow ? 1.5 : 0
                var codeAttr = AttributedString(codeText)
                codeAttr.font = codeFont
                codeAttr.foregroundColor = theme.roleColor(.done)
                if !nextText.isEmpty {
                    InlineCodeSpacing.applyingKern(&codeAttr, trailingKern: InlineCodePillTextRenderer.horizontalPad + extraGap)
                } else {
                    InlineCodeSpacing.applyingKern(&codeAttr, trailingKern: InlineCodePillTextRenderer.horizontalPad)
                }
                pieces.append(Text(codeAttr).customAttribute(InlineCodePillAttribute(bgColor: nil, extraTrailingGap: extraGap)))
                cursor = afterClose
                plainStart = cursor
            } else {
                cursor = afterOpen
            }
        }

        if plainStart < text.endIndex {
            pieces.append(Text(plainRun(String(text[plainStart..<text.endIndex]), font: baseFont, color: color)))
        }

        guard let first = pieces.first else { return Text("") }
        return pieces.dropFirst().reduce(first) { Text("\($0)\($1)") }
    }

    /// Builds an `AttributedString` styling single-line `` `backtick` `` spans in monospace on `theme.agentCodeBg`.
    static func attributedString(
        _ text: String,
        step: Typography.Step,
        weight: Font.Weight = .regular,
        color: Color,
        theme: ThemeColors
    ) -> AttributedString {
        attributedString(text, fontSize: step.rawValue, weight: weight, color: color, theme: theme)
    }

    static func attributedString(
        _ text: String,
        fontSize: CGFloat,
        weight: Font.Weight = .regular,
        color: Color,
        theme: ThemeColors
    ) -> AttributedString {
        var result = AttributedString()
        let baseFont = Typography.relative(to: fontSize, weight: weight)
        let codeFont = Typography.relative(to: fontSize, scale: ConversationMetrics.inlineCodeScale, weight: weight, design: .monospaced)

        var cursor = text.startIndex
        var plainStart = cursor

        while cursor < text.endIndex {
            guard text[cursor] == "`" else {
                cursor = text.index(after: cursor)
                continue
            }

            let afterOpen = text.index(after: cursor)
            if let close = closingBacktick(in: text, from: afterOpen) {
                if plainStart < cursor {
                    result += plainRun(String(text[plainStart..<cursor]), font: baseFont, color: color)
                }
                let codeText = String(text[afterOpen..<close])
                var codeAttr = AttributedString(codeText)
                codeAttr.font = codeFont
                codeAttr.foregroundColor = theme.roleColor(.done)
                codeAttr.backgroundColor = theme.agentCodeBg
                result += codeAttr
                cursor = text.index(after: close)
                plainStart = cursor
            } else {
                cursor = afterOpen
            }
        }

        if plainStart < text.endIndex {
            result += plainRun(String(text[plainStart..<text.endIndex]), font: baseFont, color: color)
        }

        return result
    }

    private static func closingBacktick(in text: String, from start: String.Index) -> String.Index? {
        var index = start
        while index < text.endIndex {
            let ch = text[index]
            if ch == "\n" || ch == "\r" {
                return nil
            }
            if ch == "`" {
                return index > start ? index : nil
            }
            index = text.index(after: index)
        }
        return nil
    }

    private static func plainRun(_ text: String, font: Font, color: Color) -> AttributedString {
        var attr = AttributedString(text)
        attr.font = font
        attr.foregroundColor = color
        return attr
    }
}
