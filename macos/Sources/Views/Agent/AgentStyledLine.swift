import SwiftUI
import MingaProtocol

/// One line of styled runs from the transcript, shared by assistant replies,
/// Markdown blocks, and tool call results.
struct AgentStyledLine: View {
    let runs: [Wire.StyledTextRun]
    let baseFontSize: CGFloat
    let monospaced: Bool
    var allowHorizontalScroll: Bool = true
    var softenProse: Bool = false

    @Environment(\.themeColors) private var theme

    var body: some View {
        let spacing = monospaced ? ConversationMetrics.monoOutputLineSpacing : ConversationMetrics.proseLineSpacing
        let pillBorder = theme.agentTextFg.opacity(0.08)
        if runs.isEmpty || (runs.count == 1 && runs[0].text.isEmpty) {
            Text(" ")
                .font(Typography.relative(to: baseFontSize, design: monospaced ? .monospaced : .default))
                .foregroundStyle(.clear)
                .lineSpacing(spacing)
        } else if allowHorizontalScroll && shouldScrollHorizontally {
            ScrollView(.horizontal) {
                Text(buildAttributedString(runs, baseFontSize: baseFontSize, monospaced: monospaced))
                    .font(Typography.relative(to: baseFontSize, design: monospaced ? .monospaced : .default))
                    .lineSpacing(spacing)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .modernOverlayScrollbars()
            }
        } else if !monospaced {
            Self.buildProseLineText(runs, baseFontSize: baseFontSize, theme: theme, softenProse: softenProse)
                .font(Typography.relative(to: baseFontSize, design: .default))
                .lineSpacing(spacing)
                .textRenderer(InlineCodePillTextRenderer(fillColor: theme.agentCodeBg, borderColor: pillBorder))
                .textSelection(.enabled)
        } else {
            Text(Self.buildAttributedString(runs, baseFontSize: baseFontSize, monospaced: true, theme: theme, softenProse: softenProse))
                .font(Typography.relative(to: baseFontSize, design: .monospaced))
                .lineSpacing(spacing)
                .textSelection(.enabled)
        }
    }

    static func buildProseLineText(_ runs: [Wire.StyledTextRun], baseFontSize: CGFloat, theme: ThemeColors, softenProse: Bool) -> Text {
        var pieces: [Text] = []
        pieces.reserveCapacity(runs.count)
        for index in runs.indices {
            let run = runs[index]
            var attr = buildAttributedRun(run, baseFontSize: baseFontSize, monospaced: false, inlineCodePill: true, theme: theme, softenProse: softenProse)
            let nextRun = index + 1 < runs.count ? runs[index + 1] : nil
            if run.code {
                let isLastInCodeGroup = nextRun?.code != true
                let tightFollow = isLastInCodeGroup && (nextRun.map { InlineCodeSpacing.startsWithNonWhitespace($0.text) } ?? false)
                let extraGap: CGFloat = tightFollow ? 1.5 : 0
                if isLastInCodeGroup {
                    InlineCodeSpacing.applyingKern(&attr, trailingKern: InlineCodePillTextRenderer.horizontalPad + extraGap)
                }
                let explicitBg: Color? = (run.bgR != 0 || run.bgG != 0 || run.bgB != 0)
                    ? ThemeColors.wireColor(r: run.bgR, g: run.bgG, b: run.bgB)
                    : nil
                pieces.append(Text(attr).customAttribute(InlineCodePillAttribute(bgColor: explicitBg, extraTrailingGap: extraGap)))
            } else {
                if nextRun?.code == true {
                    InlineCodeSpacing.applyingKern(&attr, beforeCode: true)
                }
                pieces.append(Text(attr))
            }
        }
        guard let first = pieces.first else { return Text("") }
        return pieces.dropFirst().reduce(first) { Text("\($0)\($1)") }
    }

    static func buildAttributedString(_ runs: [Wire.StyledTextRun], baseFontSize: CGFloat = ConversationMetrics.proseFontSize, monospaced: Bool = false, theme: ThemeColors, softenProse: Bool = false) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            result += buildAttributedRun(run, baseFontSize: baseFontSize, monospaced: monospaced, inlineCodePill: false, theme: theme, softenProse: softenProse)
        }
        return result
    }

    private func buildAttributedString(_ runs: [Wire.StyledTextRun], baseFontSize: CGFloat = ConversationMetrics.proseFontSize, monospaced: Bool = false) -> AttributedString {
        Self.buildAttributedString(runs, baseFontSize: baseFontSize, monospaced: monospaced, theme: theme, softenProse: softenProse)
    }

    static func buildAttributedRun(_ run: Wire.StyledTextRun, baseFontSize: CGFloat, monospaced: Bool, inlineCodePill: Bool, theme: ThemeColors, softenProse: Bool) -> AttributedString {
        var attr = AttributedString(run.text)
        let isLink = run.linkURL != nil
        let shouldSoften = softenProse && !monospaced && !run.bold && !run.code && !isLink
        let alpha = shouldSoften ? ConversationMetrics.proseOpacity : 1.0
        let fg = Color(
            red: Double(run.fgR) / 255.0,
            green: Double(run.fgG) / 255.0,
            blue: Double(run.fgB) / 255.0
        )
        // Only apply foreground if not all zeros (default/unstyled)
        if run.fgR != 0 || run.fgG != 0 || run.fgB != 0 {
            attr.foregroundColor = shouldSoften ? fg.opacity(alpha) : fg
        } else {
            attr.foregroundColor = shouldSoften ? theme.agentTextFg.opacity(alpha) : theme.agentTextFg
        }
        // Non-code runs or monospaced code blocks apply background directly; inline code pills draw rounded backgrounds via TextRenderer.
        if !inlineCodePill || !run.code {
            if run.bgR != 0 || run.bgG != 0 || run.bgB != 0 {
                attr.backgroundColor = Color(
                    red: Double(run.bgR) / 255.0,
                    green: Double(run.bgG) / 255.0,
                    blue: Double(run.bgB) / 255.0
                )
            } else if run.code && !monospaced {
                attr.backgroundColor = theme.agentCodeBg
            }
        }
        let runMonospaced = monospaced || run.code
        let design: Font.Design = runMonospaced ? .monospaced : .default
        let scale: CGFloat = (run.code && !monospaced) ? ConversationMetrics.inlineCodeScale : 1
        if run.bold && run.italic {
            attr.font = Typography.relative(to: baseFontSize, scale: scale, weight: .semibold, design: design).italic()
        } else if run.bold {
            attr.font = Typography.relative(to: baseFontSize, scale: scale, weight: .semibold, design: design)
        } else if run.italic {
            attr.font = Typography.relative(to: baseFontSize, scale: scale, design: design).italic()
        } else if runMonospaced {
            attr.font = Typography.relative(to: baseFontSize, scale: scale, design: .monospaced)
        }
        if run.underline {
            attr.underlineStyle = .single
        }
        if let url = Self.safeLinkURL(run.linkURL) {
            attr.link = url
        }
        return attr
    }

    private var shouldScrollHorizontally: Bool {
        let textRuns = runs.filter { !$0.text.isEmpty }
        return !textRuns.isEmpty && textRuns.allSatisfy(\.code)
    }

    static func safeLinkURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https":
            guard let host = url.host, !host.isEmpty else { return nil }
            return url
        case "mailto":
            guard !url.path.isEmpty else { return nil }
            return url
        default:
            return nil
        }
    }
}

/// Contiguous multi-line block of styled runs rendered as one selectable `Text`
/// so pointer drag-selection spans continuously across lines and copies with newlines.
struct AgentStyledBlock: View {
    let lines: [[Wire.StyledTextRun]]
    let baseFontSize: CGFloat
    let monospaced: Bool
    var allowHorizontalScroll: Bool = true
    var softenProse: Bool = false

    @Environment(\.themeColors) private var theme

    var body: some View {
        let spacing = monospaced ? ConversationMetrics.monoOutputLineSpacing : ConversationMetrics.proseLineSpacing
        let pillBorder = theme.agentTextFg.opacity(0.08)
        if lines.isEmpty {
            EmptyView()
        } else if lines.count == 1 {
            AgentStyledLine(
                runs: lines[0],
                baseFontSize: baseFontSize,
                monospaced: monospaced,
                allowHorizontalScroll: allowHorizontalScroll,
                softenProse: softenProse
            )
        } else if monospaced {
            Text(Self.buildMonospacedBlock(lines, baseFontSize: baseFontSize, theme: theme, softenProse: softenProse))
                .font(Typography.relative(to: baseFontSize, design: .monospaced))
                .lineSpacing(spacing)
                .textSelection(.enabled)
        } else {
            Self.buildProseBlockText(lines, baseFontSize: baseFontSize, theme: theme, softenProse: softenProse)
                .font(Typography.relative(to: baseFontSize, design: .default))
                .lineSpacing(spacing)
                .textRenderer(InlineCodePillTextRenderer(fillColor: theme.agentCodeBg, borderColor: pillBorder))
                .textSelection(.enabled)
        }
    }

    static func buildMonospacedBlock(
        _ lines: [[Wire.StyledTextRun]],
        baseFontSize: CGFloat,
        theme: ThemeColors,
        softenProse: Bool
    ) -> AttributedString {
        var result = AttributedString()
        for (idx, runs) in lines.enumerated() {
            if idx > 0 {
                result += AttributedString("\n")
            }
            if !runs.isEmpty {
                result += AgentStyledLine.buildAttributedString(
                    runs,
                    baseFontSize: baseFontSize,
                    monospaced: true,
                    theme: theme,
                    softenProse: softenProse
                )
            }
        }
        return result
    }

    static func buildProseBlockText(
        _ lines: [[Wire.StyledTextRun]],
        baseFontSize: CGFloat,
        theme: ThemeColors,
        softenProse: Bool
    ) -> Text {
        var result = Text("")
        for (idx, runs) in lines.enumerated() {
            if idx > 0 {
                result = Text("\(result)\(Text("\n"))")
            }
            let lineText = runs.isEmpty
                ? Text("")
                : AgentStyledLine.buildProseLineText(runs, baseFontSize: baseFontSize, theme: theme, softenProse: softenProse)
            result = Text("\(result)\(lineText)")
        }
        return result
    }
}
