import MingaProtocol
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
    var leadingPadding: CGFloat = 0

    static let horizontalPad: CGFloat = 5.0
    static let verticalPad: CGFloat = 1.5
    static let borderWidth: CGFloat = 0.75
    static let borderOpacity: Double = 0.08

    // Keep horizontal displayPadding at zero by default: non-zero leading/trailing insets expand SwiftUI's Text wrapping width past the proposed container width and clip trailing words.
    var displayPadding: EdgeInsets {
        EdgeInsets(top: Self.verticalPad + 0.5, leading: leadingPadding, bottom: Self.verticalPad + 0.5, trailing: 0)
    }

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        for line in layout {
            var pillRect: CGRect?
            var pillFill: Color?
            var trailingGap: CGFloat = 0

            func flushPill() {
                guard let rect = pillRect else { return }
                let minX = leadingPadding > 0 ? rect.minX - Self.horizontalPad : max(0.5, rect.minX - Self.horizontalPad)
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

/// A contiguous inline run produced by `AgentInlineCode.parse(_:)`.
struct AgentInlineRun: Equatable, Sendable {
    var text: String
    var bold: Bool = false
    var italic: Bool = false
    var code: Bool = false
}

/// A resolved inline segment over a prompt that may carry inline image attachments.
enum AgentInlineSegment: Equatable, Sendable {
    case run(AgentInlineRun)
    case image(MessageImageAttachment)
}

/// Parses inline `` `code` `` spans and Markdown emphasis (`_italic_`, `*italic*`, `__bold__`, `**bold**`) inside plain user prompts and queue previews.
enum AgentInlineCode {
    /// Parses single-line backtick code spans, ASCII-punctuation backslash escapes, and CommonMark-style emphasis delimiters.
    static func parse(_ text: String) -> [AgentInlineRun] {
        parseSegments(text: text, images: []).compactMap { segment in
            if case .run(let run) = segment { return run }
            return nil
        }
    }

    /// Resolves inline code spans and Markdown emphasis across the entire prompt before line wrapping or image capsule layout,
    /// preserving image attachment boundaries as opaque inline objects so emphasis can span newlines and images.
    static func parseSegments(text: String, images: [MessageImageAttachment]) -> [AgentInlineSegment] {
        let rawSegments = MessageImageSegments.split(text: text, images: images)
        var tokens: [InlineToken] = []
        var delimiters: [Delimiter] = []
        var plainBuffer = ""

        func flushPlain() {
            guard !plainBuffer.isEmpty else { return }
            tokens.append(.text(plainBuffer, bold: false, italic: false, code: false))
            plainBuffer.removeAll(keepingCapacity: true)
        }

        for (segIdx, segment) in rawSegments.enumerated() {
            switch segment {
            case .image(let attachment):
                flushPlain()
                tokens.append(.image(attachment))

            case .text(let fragment):
                let chars = Array(fragment)
                let hasImageBefore = segIdx > 0 && {
                    if case .image = rawSegments[segIdx - 1] { return true }
                    return false
                }()
                let hasImageAfter = segIdx + 1 < rawSegments.count && {
                    if case .image = rawSegments[segIdx + 1] { return true }
                    return false
                }()
                var i = 0
                while i < chars.count {
                    let ch = chars[i]

                    if ch == "\\" {
                        var slashEnd = i
                        while slashEnd < chars.count && chars[slashEnd] == "\\" {
                            slashEnd += 1
                        }
                        let slashCount = slashEnd - i
                        if slashEnd < chars.count && isInlineDelimiter(chars[slashEnd]) {
                            plainBuffer.append(contentsOf: repeatElement("\\", count: slashCount / 2))
                            if slashCount.isMultiple(of: 2) {
                                i = slashEnd
                            } else {
                                plainBuffer.append(chars[slashEnd])
                                i = slashEnd + 1
                            }
                        } else {
                            plainBuffer.append(contentsOf: repeatElement("\\", count: slashCount))
                            i = slashEnd
                        }
                        continue
                    }

                    if ch == "`" {
                        if let close = closingBacktickIndex(in: chars, from: i + 1) {
                            flushPlain()
                            let codeText = String(chars[(i + 1)..<close])
                            tokens.append(.text(codeText, bold: false, italic: false, code: true))
                            i = close + 1
                        } else {
                            plainBuffer.append(ch)
                            i += 1
                        }
                        continue
                    }

                    if ch == "*" || ch == "_" {
                        flushPlain()
                        var end = i
                        while end < chars.count && chars[end] == ch {
                            end += 1
                        }
                        let runLength = end - i
                        let prev: DelimiterNeighbor = if i > 0 {
                            .char(chars[i - 1])
                        } else if hasImageBefore {
                            .image
                        } else {
                            .boundary
                        }
                        let next: DelimiterNeighbor = if end < chars.count {
                            .char(chars[end])
                        } else if hasImageAfter {
                            .image
                        } else {
                            .boundary
                        }
                        let (canOpen, canClose) = delimiterFlanking(char: ch, prev: prev, next: next)
                        let tokenIndex = tokens.count
                        tokens.append(.delim(char: ch, count: runLength, bold: false, italic: false))
                        if canOpen || canClose {
                            delimiters.append(Delimiter(
                                tokenIndex: tokenIndex,
                                char: ch,
                                originalLength: runLength,
                                remaining: runLength,
                                canOpen: canOpen,
                                canClose: canClose
                            ))
                        }
                        i = end
                        continue
                    }

                    plainBuffer.append(ch)
                    i += 1
                }
                flushPlain()
            }
        }

        resolveEmphasis(tokens: &tokens, delimiters: &delimiters)
        return coalesceSegments(tokens)
    }

    /// Groups parsed runs into wrap-friendly chunks split after whitespace while keeping code spans and adjacent punctuation together.
    static func wordGroups(from runs: [AgentInlineRun]) -> [[AgentInlineRun]] {
        var groups: [[AgentInlineRun]] = []
        var current: [AgentInlineRun] = []

        func flush() {
            guard !current.isEmpty else { return }
            groups.append(current)
            current.removeAll(keepingCapacity: true)
        }

        for run in runs {
            guard !run.text.isEmpty else { continue }
            if run.code {
                current.append(run)
                continue
            }
            var piece = ""
            for ch in run.text {
                piece.append(ch)
                if ch == " " || ch == "\t" {
                    current.append(AgentInlineRun(text: piece, bold: run.bold, italic: run.italic, code: false))
                    piece.removeAll(keepingCapacity: true)
                    flush()
                }
            }
            if !piece.isEmpty {
                current.append(AgentInlineRun(text: piece, bold: run.bold, italic: run.italic, code: false))
            }
        }
        flush()
        return groups
    }

    /// Builds a SwiftUI `Text` with inline `` `backtick` `` spans tagged for `InlineCodePillTextRenderer` and Markdown emphasis applied.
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
        Self.text(runs: parse(text), fontSize: fontSize, weight: weight, color: color, theme: theme)
    }

    static func text(
        runs: [AgentInlineRun],
        fontSize: CGFloat,
        weight: Font.Weight = .regular,
        color: Color,
        theme: ThemeColors
    ) -> Text {
        var pieces: [Text] = []
        pieces.reserveCapacity(runs.count)

        for index in runs.indices {
            let run = runs[index]
            let nextRun = index + 1 < runs.count ? runs[index + 1] : nil
            if run.code {
                let tightFollow = nextRun.map { InlineCodeSpacing.startsWithNonWhitespace($0.text) } ?? false
                let extraGap: CGFloat = tightFollow ? 1.5 : 0
                var codeAttr = AttributedString(run.text)
                codeAttr.font = font(for: run, fontSize: fontSize, baseWeight: weight)
                codeAttr.foregroundColor = theme.roleColor(.done)
                InlineCodeSpacing.applyingKern(&codeAttr, trailingKern: InlineCodePillTextRenderer.horizontalPad + extraGap)
                pieces.append(Text(codeAttr).customAttribute(InlineCodePillAttribute(bgColor: nil, extraTrailingGap: extraGap)))
            } else {
                var attr = styledRun(run, fontSize: fontSize, baseWeight: weight, color: color)
                if nextRun?.code == true {
                    InlineCodeSpacing.applyingKern(&attr, beforeCode: true)
                }
                pieces.append(Text(attr))
            }
        }

        guard let first = pieces.first else { return Text("") }
        return pieces.dropFirst().reduce(first) { Text("\($0)\($1)") }
    }

    /// Builds an `AttributedString` styling single-line `` `backtick` `` spans in monospace on `theme.agentCodeBg` and Markdown emphasis.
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
        for run in parse(text) {
            if run.code {
                var codeAttr = AttributedString(run.text)
                codeAttr.font = font(for: run, fontSize: fontSize, baseWeight: weight)
                codeAttr.foregroundColor = theme.roleColor(.done)
                codeAttr.backgroundColor = theme.agentCodeBg
                result += codeAttr
            } else {
                result += styledRun(run, fontSize: fontSize, baseWeight: weight, color: color)
            }
        }
        return result
    }

    private enum InlineToken {
        case text(String, bold: Bool, italic: Bool, code: Bool)
        case delim(char: Character, count: Int, bold: Bool, italic: Bool)
        case image(MessageImageAttachment)
    }

    private enum DelimiterNeighbor {
        case boundary
        case image
        case char(Character)

        var isWhitespace: Bool {
            switch self {
            case .boundary: true
            case .image: false
            case .char(let ch): AgentInlineCode.isUnicodeWhitespace(ch)
            }
        }

        var isPunctuation: Bool {
            switch self {
            case .boundary: false
            case .image: true
            case .char(let ch): AgentInlineCode.isUnicodePunctuation(ch)
            }
        }
    }

    private struct Delimiter {
        let tokenIndex: Int
        let char: Character
        let originalLength: Int
        var remaining: Int
        let canOpen: Bool
        let canClose: Bool
        var active: Bool = true
    }

    private struct OpenerBottomKey: Hashable {
        let char: Character
        let closerLengthMod3: Int
        let closerCanOpen: Bool
    }

    private static func resolveEmphasis(tokens: inout [InlineToken], delimiters: inout [Delimiter]) {
        var openersBottom: [OpenerBottomKey: Int] = [:]
        var closerIdx = 0

        while closerIdx < delimiters.count {
            guard delimiters[closerIdx].active,
                  delimiters[closerIdx].canClose,
                  delimiters[closerIdx].remaining > 0 else {
                closerIdx += 1
                continue
            }

            let closer = delimiters[closerIdx]
            let bottomKey = OpenerBottomKey(
                char: closer.char,
                closerLengthMod3: closer.originalLength % 3,
                closerCanOpen: closer.canOpen
            )
            let bottom = openersBottom[bottomKey] ?? -1

            var openerIdx: Int?
            var search = closerIdx - 1
            while search > bottom {
                let candidate = delimiters[search]
                if candidate.active,
                   candidate.canOpen,
                   candidate.remaining > 0,
                   candidate.char == closer.char {
                    let ruleOfThreeViolation =
                        (candidate.canClose || closer.canOpen)
                        && !closer.originalLength.isMultiple(of: 3)
                        && (candidate.originalLength + closer.originalLength).isMultiple(of: 3)
                    if !ruleOfThreeViolation {
                        openerIdx = search
                        break
                    }
                }
                search -= 1
            }

            guard let matchedOpenerIdx = openerIdx else {
                openersBottom[bottomKey] = closerIdx - 1
                if !closer.canOpen {
                    delimiters[closerIdx].active = false
                }
                closerIdx += 1
                continue
            }

            let isStrong = delimiters[matchedOpenerIdx].remaining >= 2 && delimiters[closerIdx].remaining >= 2
            let consume = isStrong ? 2 : 1

            let startToken = delimiters[matchedOpenerIdx].tokenIndex + 1
            let endToken = delimiters[closerIdx].tokenIndex
            if startToken < endToken {
                for idx in startToken..<endToken {
                    switch tokens[idx] {
                    case .text(let value, let bold, let italic, let code):
                        if code {
                            // Match MingaAgent.Markdown: bold applies to inline code spans; italic leaves inline code upright.
                            tokens[idx] = .text(value, bold: bold || isStrong, italic: italic, code: true)
                        } else {
                            tokens[idx] = .text(value, bold: bold || isStrong, italic: italic || !isStrong, code: false)
                        }
                    case .delim(let ch, let count, let bold, let italic):
                        tokens[idx] = .delim(char: ch, count: count, bold: bold || isStrong, italic: italic || !isStrong)
                    case .image:
                        break
                    }
                }
            }

            delimiters[matchedOpenerIdx].remaining -= consume
            delimiters[closerIdx].remaining -= consume

            if case .delim(let ch, let count, let bold, let italic) = tokens[delimiters[matchedOpenerIdx].tokenIndex] {
                tokens[delimiters[matchedOpenerIdx].tokenIndex] = .delim(char: ch, count: max(0, count - consume), bold: bold, italic: italic)
            }
            if case .delim(let ch, let count, let bold, let italic) = tokens[delimiters[closerIdx].tokenIndex] {
                tokens[delimiters[closerIdx].tokenIndex] = .delim(char: ch, count: max(0, count - consume), bold: bold, italic: italic)
            }

            if matchedOpenerIdx + 1 < closerIdx {
                for mid in (matchedOpenerIdx + 1)..<closerIdx {
                    delimiters[mid].active = false
                }
            }

            if delimiters[matchedOpenerIdx].remaining == 0 {
                delimiters[matchedOpenerIdx].active = false
            }

            if delimiters[closerIdx].remaining == 0 {
                delimiters[closerIdx].active = false
                closerIdx += 1
            }
        }
    }

    private static func coalesceSegments(_ tokens: [InlineToken]) -> [AgentInlineSegment] {
        var result: [AgentInlineSegment] = []
        for token in tokens {
            switch token {
            case .image(let attachment):
                result.append(.image(attachment))
            case .text(let value, let bold, let italic, let code):
                appendRun(AgentInlineRun(text: value, bold: bold, italic: italic, code: code), to: &result)
            case .delim(let ch, let count, let bold, let italic):
                guard count > 0 else { continue }
                appendRun(AgentInlineRun(text: String(repeating: ch, count: count), bold: bold, italic: italic, code: false), to: &result)
            }
        }
        return result
    }

    private static func appendRun(_ run: AgentInlineRun, to result: inout [AgentInlineSegment]) {
        if case .run(var last) = result.last,
           !last.code, !run.code,
           last.bold == run.bold,
           last.italic == run.italic {
            last.text += run.text
            result[result.count - 1] = .run(last)
        } else {
            result.append(.run(run))
        }
    }

    private static func closingBacktickIndex(in chars: [Character], from start: Int) -> Int? {
        var index = start
        while index < chars.count {
            let ch = chars[index]
            if ch == "\n" || ch == "\r" {
                return nil
            }
            if ch == "`" {
                return index > start ? index : nil
            }
            index += 1
        }
        return nil
    }

    private static func delimiterFlanking(char: Character, prev: DelimiterNeighbor, next: DelimiterNeighbor) -> (canOpen: Bool, canClose: Bool) {
        let prevIsWhitespace = prev.isWhitespace
        let nextIsWhitespace = next.isWhitespace
        let prevIsPunct = prev.isPunctuation
        let nextIsPunct = next.isPunctuation

        let leftFlanking = !nextIsWhitespace && (!nextIsPunct || prevIsWhitespace || prevIsPunct)
        let rightFlanking = !prevIsWhitespace && (!prevIsPunct || nextIsWhitespace || nextIsPunct)

        if char == "_" {
            let canOpen = leftFlanking && (!rightFlanking || prevIsPunct)
            let canClose = rightFlanking && (!leftFlanking || nextIsPunct)
            return (canOpen, canClose)
        }
        return (leftFlanking, rightFlanking)
    }

    private static func isInlineDelimiter(_ ch: Character) -> Bool {
        ch == "_" || ch == "*" || ch == "`"
    }

    private static func isUnicodeWhitespace(_ ch: Character) -> Bool {
        ch.isWhitespace || ch.isNewline
    }

    private static func isASCIIPunctuation(_ ch: Character) -> Bool {
        guard ch.utf8.count == 1, let byte = ch.utf8.first else { return false }
        return (0x21...0x2F).contains(byte)
            || (0x3A...0x40).contains(byte)
            || (0x5B...0x60).contains(byte)
            || (0x7B...0x7E).contains(byte)
    }

    private static func isUnicodePunctuation(_ ch: Character) -> Bool {
        if isASCIIPunctuation(ch) { return true }
        guard let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation,
             .closePunctuation, .initialPunctuation, .finalPunctuation,
             .otherPunctuation:
            return true
        default:
            return false
        }
    }

    private static func font(for run: AgentInlineRun, fontSize: CGFloat, baseWeight: Font.Weight) -> Font {
        let design: Font.Design = run.code ? .monospaced : .default
        let scale: CGFloat = run.code ? ConversationMetrics.inlineCodeScale : 1
        let weight: Font.Weight = run.bold ? boldWeight(from: baseWeight) : baseWeight
        let base = Typography.relative(to: fontSize, scale: scale, weight: weight, design: design)
        return run.italic && !run.code ? base.italic() : base
    }

    private static func boldWeight(from baseWeight: Font.Weight) -> Font.Weight {
        switch baseWeight {
        case .ultraLight, .thin, .light, .regular, .medium: .semibold
        default: baseWeight
        }
    }

    private static func styledRun(_ run: AgentInlineRun, fontSize: CGFloat, baseWeight: Font.Weight, color: Color) -> AttributedString {
        var attr = AttributedString(run.text)
        attr.font = font(for: run, fontSize: fontSize, baseWeight: baseWeight)
        attr.foregroundColor = color
        return attr
    }
}
