import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

@Suite("Agent prompt completion popup")
@MainActor
struct AgentPromptCompletionPopupTests {
    private func slashCompletion(
        candidates: [Wire.PromptCompletion.Candidate],
        selected: UInt8 = 0,
        note: String = ""
    ) -> Wire.PromptCompletion {
        Wire.PromptCompletion(
            type: 1,
            selected: selected,
            anchorLine: 0,
            anchorCol: 0,
            candidates: candidates,
            note: note
        )
    }

    @Test("Provider groups emit one heading per contiguous group, including at index zero")
    func groupedProviderHeadings() throws {
        let candidates = [
            Wire.PromptCompletion.Candidate(
                name: "Claude Sonnet 4.5",
                detail: "200k context",
                id: "model anthropic:claude-sonnet-4-5",
                tag: "current · Low ›",
                group: "anthropic API"
            ),
            Wire.PromptCompletion.Candidate(
                name: "Claude Opus 4",
                detail: "200k context",
                id: "model anthropic:claude-opus-4",
                tag: "Medium ›",
                group: "anthropic API"
            ),
            Wire.PromptCompletion.Candidate(
                name: "GPT-4o",
                detail: "128k context",
                id: "model openai:gpt-4o",
                tag: "Medium",
                group: "openai API"
            ),
            Wire.PromptCompletion.Candidate(
                name: "Claude Code · agent provider",
                detail: "Ready: user@example.com",
                id: "model claude_code",
                tag: "",
                group: "Agent providers"
            )
        ]

        #expect(AgentPromptCompletionPopup.heading(candidates, at: 0) == "anthropic API")
        #expect(AgentPromptCompletionPopup.heading(candidates, at: 1) == nil)
        #expect(AgentPromptCompletionPopup.heading(candidates, at: 2) == "openai API")
        #expect(AgentPromptCompletionPopup.heading(candidates, at: 3) == "Agent providers")

        let view = AgentPromptCompletionPopup(
            completion: slashCompletion(candidates: candidates),
            accept: { _ in }
        )
        .environment(\.themeColors, PreviewFixtures.theme())

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(texts.filter { $0 == "anthropic API" }.count == 1)
        #expect(texts.filter { $0 == "openai API" }.count == 1)
        #expect(texts.filter { $0 == "Agent providers" }.count == 1)
    }

    @Test("Current models show a styled current badge alongside any thinking tag and accept clicks")
    func currentTagAndSelection() throws {
        let candidates = [
            Wire.PromptCompletion.Candidate(
                name: "Claude Sonnet 4.5",
                detail: "200k context",
                id: "model anthropic:claude-sonnet-4-5",
                tag: "current · Low ›",
                group: "anthropic API"
            ),
            Wire.PromptCompletion.Candidate(
                name: "Plain Model",
                detail: "32k context",
                id: "model openai:plain",
                tag: "current",
                group: "openai API"
            ),
            Wire.PromptCompletion.Candidate(
                name: "Other Model",
                detail: "128k context",
                id: "model openai:other",
                tag: "High ›",
                group: "openai API"
            )
        ]

        var accepted: [String] = []
        let view = AgentPromptCompletionPopup(
            completion: slashCompletion(candidates: candidates, selected: 0),
            accept: { accepted.append($0) }
        )
        .environment(\.themeColors, PreviewFixtures.theme())

        let inspected = try view.inspect()
        let currentBadges = inspected.findAll(ViewType.Text.self).filter { (try? $0.string()) == "current" }
        #expect(currentBadges.count == 2)
        for badge in currentBadges {
            #expect(try badge.attributes().font() == Typography.font(.small, weight: .medium))
        }

        let trailingLevel = try inspected.find(text: "Low ›")
        #expect(try trailingLevel.attributes().font() == Typography.font(.body))

        let plainLevel = try inspected.find(text: "High ›")
        #expect(try plainLevel.attributes().font() == Typography.font(.body))

        let buttons = inspected.findAll(ViewType.Button.self)
        #expect(buttons.count == 3)
        #expect(try buttons[0].accessibilityLabel().string() == "Claude Sonnet 4.5, 200k context, current · Low ›")
        #expect(try buttons[2].accessibilityLabel().string() == "Other Model, 128k context, High ›")

        try buttons[2].tap()
        #expect(accepted == ["model openai:other"])
    }

    @Test("Matched letters highlight the matching range while unmatched rows keep plain styling")
    func matchedLetterHighlighting() throws {
        let theme = PreviewFixtures.theme()
        let matched = Wire.PromptCompletion.Candidate(
            name: "Claude Sonnet 4.5",
            detail: "200k context",
            id: "model anthropic:claude-sonnet-4-5",
            tag: "",
            group: "anthropic API",
            matches: [7, 8, 9]
        )
        let unmatched = Wire.PromptCompletion.Candidate(
            name: "Claude Opus 4",
            detail: "200k context",
            id: "model anthropic:claude-opus-4",
            tag: "",
            group: "anthropic API",
            matches: []
        )

        let view = AgentPromptCompletionPopup(
            completion: slashCompletion(candidates: [matched, unmatched]),
            accept: { _ in }
        )
        .environment(\.themeColors, theme)

        let inspected = try view.inspect()
        #expect((try? inspected.find(text: "Claude Sonnet 4.5")) != nil)
        #expect((try? inspected.find(text: "Claude Opus 4")) != nil)

        let highlighted = TextHighlighting.attributedString(
            matched.name,
            matchPositions: Set(matched.matches.map(Int.init)),
            baseFont: Typography.font(.emphasis),
            matchFont: Typography.font(.emphasis, weight: .semibold),
            baseColor: theme.popupFg,
            matchColor: theme.accent
        )

        let runs = Array(highlighted.runs)
        let matchRun = try #require(runs.first { String(highlighted[$0.range].characters) == "Son" })
        #expect(matchRun.foregroundColor == theme.accent)
        #expect(matchRun.font == Typography.font(.emphasis, weight: .semibold))

        let prefixRun = try #require(runs.first { String(highlighted[$0.range].characters) == "Claude " })
        #expect(prefixRun.foregroundColor == theme.popupFg)
        #expect(prefixRun.font == Typography.font(.emphasis))
    }

    @Test("Thinking level drill-down renders its model-and-provider header, marks current, and submits chosen level")
    func thinkingLevelDrillDownLayout() throws {
        let heading = "Thinking · Claude Sonnet 4.5 on anthropic API"
        let levels = [
            Wire.PromptCompletion.Candidate(name: "Off", id: "off", tag: "", group: heading),
            Wire.PromptCompletion.Candidate(name: "Low", id: "low", tag: "current", group: heading),
            Wire.PromptCompletion.Candidate(name: "High", id: "high", tag: "", group: heading)
        ]

        var chosenLevel: String?
        let view = AgentPromptCompletionPopup(
            completion: slashCompletion(candidates: levels, selected: 1),
            accept: { chosenLevel = $0 }
        )
        .environment(\.themeColors, PreviewFixtures.theme())

        let inspected = try view.inspect()
        let headers = inspected.findAll(ViewType.Text.self).filter { (try? $0.string()) == heading }
        #expect(headers.count == 1)

        let currentBadges = inspected.findAll(ViewType.Text.self).filter { (try? $0.string()) == "current" }
        #expect(currentBadges.count == 1)

        let buttons = inspected.findAll(ViewType.Button.self)
        #expect(try buttons.map { try $0.accessibilityLabel().string() } == [
            "Off",
            "Low, current",
            "High"
        ])

        try buttons[2].tap()
        #expect(chosenLevel == "high")
    }
}
