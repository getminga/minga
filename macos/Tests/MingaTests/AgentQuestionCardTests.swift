import AppKit
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

@Suite("Agent clarification card")
@MainActor
struct AgentQuestionCardTests {
    private let option = AgentQuestionOffer.Option(
        label: "Keep the modeline segment short and put reset details in the tooltip",
        description: "Show the full provider reset timestamp, including the time zone, in the tooltip. The modeline can stay short even when a conversation is in a narrow split.",
        recommended: true, checked: true
    )

    private func card(focused: Bool = true, typed: String = "", queueNote: String = "") -> AgentQuestionOffer {
        AgentQuestionOffer(
            offer: 257, focused: focused, step: 1,
            steps: [.init(header: "Reset", answered: true), .init(header: "Where", answered: false)],
            prompt: String(repeating: "Where should Minga show the reset time when the provider sends conflicting facts? ", count: 6),
            multiSelect: true, options: [option, .init(label: "Tasks drawer", description: option.description, recommended: false, checked: false)],
            highlight: 0, typed: typed, editing: false, cursor: 0,
            submitLabel: "Submit · 1 of 2 answered", queueNote: queueNote
        )
    }

    @Test("A click sends the rendered alternative even while the composer has focus")
    func displayedOptionAction() throws {
        let model = card(focused: false)
        let recorder = LocalActionRecorder<AgentQuestionRequest>()
        let view = AgentQuestionCard(question: model, sendAction: recorder.handler)
        let row = view.optionRow(option, index: 0).environment(\.themeColors, PreviewFixtures.theme())
        let button = try row.inspect().find(ViewType.Button.self)
        #expect(try button.accessibilityLabel().string() == option.label)
        #expect(try button.accessibilityValue().string() == "Recommended, Checked")
        try button.tap()
        #expect(recorder.actions.count == 1)
        let request = try #require(recorder.actions.first)
        #expect(FrontendActionComposition.outbound(AgentChatView.Action.question(request)) ==
                .agentQuestionAction(offer: 257, step: 1, action: .choose, index: 0))
    }

    @Test("The long option wraps instead of widening a narrow pane")
    func optionWraps() {
        let view = AgentQuestionCard(question: card(), sendAction: { _ in })
        let row = view.optionRow(option, index: 0).environment(\.themeColors, PreviewFixtures.theme())
        let host = NSHostingController(rootView: row)
        let wide = host.sizeThatFits(in: CGSize(width: 780, height: 1000))
        let narrow = host.sizeThatFits(in: CGSize(width: 280, height: 1000))
        #expect(narrow.width <= 280)
        #expect(narrow.height > wide.height)
    }

    @Test("The typed answer wraps and grows to a six-line viewport")
    func answerHeight() {
        let view = QuestionAnswerTextView()
        func fit(_ text: String, width: CGFloat) -> CGSize {
            view.update(text: text, cursor: text.count, textColor: .textColor,
                        placeholderColor: .secondaryLabelColor, caretColor: .controlAccentColor)
            return view.fittingSize(width: width)
        }
        let single = fit("Clock time", width: 260)
        let sentence = String(repeating: "Clock time with a time zone. ", count: 5)
        let wide = fit(sentence, width: 800)
        let narrow = fit(sentence, width: 210)
        #expect(narrow.width == 210 && narrow.height > wide.height)
        let six = fit(Array(repeating: "Clock time", count: 6).joined(separator: "\n"), width: 260)
        let dozen = fit(Array(repeating: "Clock time", count: 12).joined(separator: "\n"), width: 260)
        #expect(six.height > single.height * 5)
        #expect(six.height == dozen.height)
    }

    @Test("The composer Send action queues the draft against the active turn during a clarification")
    func pendingComposerSend() throws {
        let target = AgentQueueTarget(turn: .init(sessionID: "session", requestID: "turn"), sequence: 9)
        let state = AgentChatState()
        state.update(visible: true, status: .approvalWaiting, model: "model", thinkingLevel: "", prompt: "unfinished draft",
                     promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 4, promptMode: .insert,
                     promptVisibleRows: 1, promptCompletion: nil, question: card(focused: false),
                     stopTarget: target.turn, promptPresentation: 42, queueTarget: target, promptFocused: true)
        let recorder = LocalActionRecorder<AgentPromptView.Action>()
        let buttons = AgentPromptActionButtons(state: state, sendAction: recorder.handler)
            .environment(\.themeColors, PreviewFixtures.theme())
        let send = try buttons.inspect().find(ViewType.Button.self) { button in
            (try? button.accessibilityLabel().string()) == "Send"
        }
        #expect(!send.isDisabled())
        try send.tap()
        #expect(recorder.actions == [.queue(followUp: false, target: target)])
        #expect(state.prompt == "unfinished draft")
        #expect(state.promptFocused)
        let steer = try buttons.inspect().find(ViewType.Button.self) { button in
            (try? button.accessibilityLabel().string()) == "Steer"
        }
        #expect(!steer.isDisabled())
        try steer.tap()
        #expect(recorder.actions == [.queue(followUp: false, target: target), .queue(followUp: false, target: target)])

        state.update(visible: true, status: .approvalWaiting, model: "model", thinkingLevel: "", prompt: "",
                     promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0, promptMode: .insert,
                     promptVisibleRows: 1, promptCompletion: nil, question: card(focused: false),
                     stopTarget: target.turn, promptPresentation: 42, queueTarget: target, promptFocused: true)
        for label in ["Send", "Steer"] {
            let emptyButton = try buttons.inspect().find(ViewType.Button.self) { button in
                (try? button.accessibilityLabel().string()) == label
            }
            #expect(emptyButton.isDisabled())
        }
    }

    @Test("A short conversation allocates its height to the card body without displacing the composer or footer")
    func pinnedCardLayout() throws {
        let state = AgentChatState()
        state.update(visible: true, status: .approvalWaiting, model: "model", thinkingLevel: "", prompt: "draft",
                     promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0, promptMode: .normal,
                     promptVisibleRows: 1, promptCompletion: nil, question: card(typed: "my separate answer"))
        state.publishConversationPaneGeometry(.init(cellWidth: 8, rowPitch: 20, columns: 42, rows: 22, verticalSeparators: []))
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        let root = AgentChatView(state: state, isInsertMode: false, sendAction: { _ in })
            .environment(\.themeColors, PreviewFixtures.theme())
            .environment(\.agentPromptSurface, AgentPromptSurface { _ in AnyView(Color.clear.frame(height: 20)) })
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(x: 0, y: 0, width: 340, height: 440)
        host.layoutSubtreeIfNeeded()
        func part(_ name: String) throws -> CGRect {
            try #require(recorder.frames.first { $0.name == name }).frame
        }
        let pane = try part("conversation.pane")
        let header = try part("question.header")
        let body = try part("question.body")
        let footer = try part("question.footer")
        let composer = try part("conversation.composer")
        #expect(header.minY >= pane.minY)
        #expect(header.maxY <= body.minY && body.height > 0)
        #expect(body.maxY <= footer.minY && footer.height > 0)
        #expect(footer.maxY <= composer.minY && composer.height > 0)
        #expect(abs(composer.maxY - pane.maxY) < 1)
    }
}
