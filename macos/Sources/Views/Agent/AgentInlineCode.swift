import SwiftUI

/// Parses inline `` `code` `` spans inside plain user prompts and queue previews into styled monospaced runs.
enum AgentInlineCode {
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
