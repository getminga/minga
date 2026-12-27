import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

extension AgentPromptPresentationTests {
    @Test("Send and Stop are icon buttons whose actions and enablement hold across prompt modes",
          arguments: [EditorMode.insert, .normal, .visual, .operatorPending, .replace])
    func completeControls(mode: EditorMode) throws {
        let target = AgentStopTarget(sessionID: "displayed-session", requestID: "displayed-request")
        let state = AgentChatState(prompt: "a multiline\nprompt", promptMode: mode, promptVisibleRows: 2)
        var actions: [AgentPromptView.Action] = []
        let control = AgentPromptActionButtons(state: state, sendAction: { actions.append($0) })
            .environment(\.themeColors, ThemeColors())
        #expect(try control.inspect().findAll(ViewType.Button.self)[0].isDisabled())
        let queue = AgentQueueTarget(turn: target, sequence: 43)
        state.update(visible: true, status: .idle, model: "", thinkingLevel: "", prompt: state.prompt, promptLineCount: state.promptLineCount, promptCursorLine: state.promptCursorLine, promptCursorCol: state.promptCursorCol, promptMode: mode, promptVisibleRows: 2, promptCompletion: nil, promptPresentation: 42)
        let idle = try control.inspect().findAll(ViewType.Button.self)
        #expect(try idle.map { try $0.accessibilityLabel().string() } == ["Send"])
        #expect(try idle[0].help().string() == "Send (↩)")
        #expect(try !idle[0].isDisabled())
        try idle[0].tap()
        #expect(actions == [.submit(generation: 42, offer: 0)])
        state.update(visible: true, status: .thinking, model: "", thinkingLevel: "", prompt: state.prompt, promptLineCount: state.promptLineCount, promptCursorLine: state.promptCursorLine, promptCursorCol: state.promptCursorCol, promptMode: mode, promptVisibleRows: 2, promptCompletion: nil, stopTarget: target, promptPresentation: 42, queueTarget: queue)
        // While Minga works, Send queues the draft for after the turn and Stop stops it.
        let active = try control.inspect().findAll(ViewType.Button.self)
        #expect(try active.map { try $0.accessibilityLabel().string() } == ["Send", "Stop"])
        #expect(try active.map { try $0.help().string() } == ["Queue for after this turn (↩); send now (⌃↩)", "Stop (⌘.)"])
        #expect(try active.map { try $0.isDisabled() } == [false, false])
        try active[0].tap()
        try active[1].tap()
        #expect(actions == [.submit(generation: 42, offer: 0), .queue(generation: 42, offer: 0, followUp: true, target: queue), .abort(target)])
        state.prompt = ""
        let empty = try control.inspect().findAll(ViewType.Button.self)
        #expect(try empty.map { try $0.accessibilityLabel().string() } == ["Stop"])
        #expect(try empty.map { try $0.isDisabled() } == [false])
        publishStopTarget(nil, to: state, status: .idle)
        let idleEmpty = try control.inspect().findAll(ViewType.Button.self)
        #expect(try idleEmpty.map { try $0.accessibilityLabel().string() } == ["Send"])
        #expect(try idleEmpty.allSatisfy { try $0.isDisabled() })
    }

    @Test("A starting session keeps the draft and disables Send until the conversation is live")
    func startingControls() throws {
        let state = AgentChatState(prompt: "typed while starting", promptMode: .insert, promptVisibleRows: 1)
        var actions: [AgentPromptView.Action] = []
        let control = AgentPromptActionButtons(state: state, sendAction: { actions.append($0) })
            .environment(\.themeColors, ThemeColors())
        state.update(visible: true, status: .idle, model: "", thinkingLevel: "", prompt: state.prompt, promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 20, promptMode: .insert, promptVisibleRows: 1, promptCompletion: nil, promptPresentation: 7, lifecycle: .starting(notice: AgentLifecycleNotice(headline: "Starting Agent", note: "")))
        #expect(try control.inspect().findAll(ViewType.Button.self)[0].isDisabled())
        #expect(state.prompt == "typed while starting")
        state.update(visible: true, status: .idle, model: "", thinkingLevel: "", prompt: state.prompt, promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 20, promptMode: .insert, promptVisibleRows: 1, promptCompletion: nil, promptPresentation: 7, lifecycle: .conversation)
        let send = try control.inspect().findAll(ViewType.Button.self)[0]
        #expect(!send.isDisabled())
        try send.tap()
        #expect(actions == [.submit(generation: 7, offer: 0)])
    }

    @Test("Continue stays enabled for an empty draft and acts on the stopped request")
    func continueAfterStop() throws {
        let target = AgentStopTarget(sessionID: "displayed-session", requestID: "stopped-request")
        let stopped = AgentStatus(rawValue: 7)
        let state = AgentChatState(status: stopped, prompt: "", promptMode: .insert, promptVisibleRows: 1)
        state.update(visible: true, status: stopped, model: "", thinkingLevel: "", prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0, promptMode: .insert, promptVisibleRows: 1, promptCompletion: nil, continueTarget: target)
        var actions: [AgentPromptView.Action] = []
        let control = AgentPromptActionButtons(state: state, sendAction: { actions.append($0) })
            .environment(\.themeColors, ThemeColors())

        let buttons = try control.inspect().findAll(ViewType.Button.self)
        #expect(try buttons.map { try $0.accessibilityLabel().string() } == ["Continue"])
        let button = buttons[0]
        #expect(try button.accessibilityLabel().string() == "Continue")
        #expect(!button.isDisabled())
        try button.tap()
        #expect(actions == [.resume(target)])

        publishStopTarget(nil, to: state, status: .idle)
        let after = try control.inspect().findAll(ViewType.Button.self)[0]
        #expect(try after.accessibilityLabel().string() == "Send")
        #expect(after.isDisabled())
    }

    @Test("Awaiting approval retains enabled Stop and draft in every prompt mode",
          arguments: [EditorMode.insert, .normal, .visual, .operatorPending, .replace])
    func waitingControls(mode: EditorMode) throws {
        let draft = "unfinished é界\nsecond line"
        let state = AgentChatState(status: .approvalWaiting, prompt: draft, promptCursorLine: 1, promptCursorCol: 4, promptMode: mode, promptVisibleRows: 2)
        let target = AgentStopTarget(sessionID: "waiting-session", requestID: "waiting-request")
        publishStopTarget(target, to: state, status: .approvalWaiting)
        var actions: [AgentPromptView.Action] = []
        let control = AgentPromptActionButtons(state: state, sendAction: { actions.append($0) })
            .environment(\.themeColors, ThemeColors())
        let button = try #require(control.inspect().findAll(ViewType.Button.self).first {
            (try? $0.accessibilityLabel().string()) == "Stop"
        })
        #expect(!button.isDisabled())
        #expect(try button.accessibilityLabel().string() == "Stop")
        try button.tap()
        #expect(actions == [.abort(target)])
        #expect(state.prompt == draft)
        #expect(state.promptMode == mode)
        #expect(state.promptCursorLine == 1 && state.promptCursorCol == 4)
        #expect(state.hasActiveTurn)
        state.prompt = ""
        let stopOnly = try control.inspect().findAll(ViewType.Button.self)
        #expect(try stopOnly.map { try $0.accessibilityLabel().string() } == ["Stop"])
        #expect(try !stopOnly[0].isDisabled())
        try stopOnly[0].tap()
        #expect(actions == [.abort(target), .abort(target)])
    }

}
