import AppKit
import MingaCore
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

    @Test("In-flight stopping renders Stopping... and disables duplicate Stop while keeping Send/Queue intact")
    func stoppingStateDisablesDuplicateStop() throws {
        let target = AgentStopTarget(sessionID: "displayed-session", requestID: "active-request")
        let queue = AgentQueueTarget(turn: target, sequence: 7)
        let state = AgentChatState(status: .thinking, prompt: "follow up", promptMode: .insert, promptVisibleRows: 1)
        state.update(
            visible: true, status: .thinking, model: "", thinkingLevel: "",
            prompt: "follow up", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 9,
            promptMode: .insert, promptVisibleRows: 1, promptCompletion: nil,
            stopTarget: target, stopping: true, promptPresentation: 42, queueTarget: queue
        )
        var actions: [AgentPromptView.Action] = []
        let control = AgentPromptActionButtons(state: state, sendAction: { actions.append($0) })
            .environment(\.themeColors, ThemeColors())

        let buttons = try control.inspect().findAll(ViewType.Button.self)
        #expect(try buttons.map { try $0.accessibilityLabel().string() } == ["Send", "Stopping..."])
        #expect(try buttons.map { try $0.isDisabled() } == [false, true])
        #expect(try buttons[1].find(ViewType.Text.self).string() == "Stopping...")
        #expect(throws: (any Error).self) { try buttons[1].tap() }
        #expect(actions.isEmpty)

        // Settling clears stopping back to normal Stop (or idle Send when turn ends).
        state.update(
            visible: true, status: .thinking, model: "", thinkingLevel: "",
            prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
            promptMode: .insert, promptVisibleRows: 1, promptCompletion: nil,
            stopTarget: target, stopping: false, promptPresentation: 42, queueTarget: queue
        )
        let resumed = try control.inspect().findAll(ViewType.Button.self)
        #expect(try resumed.map { try $0.accessibilityLabel().string() } == ["Stop"])
        #expect(try !resumed[0].isDisabled())
        try resumed[0].tap()
        #expect(actions == [.abort(target)])
    }

    @Test("Committed 0x1E frame carries stopping into AgentPromptView and clears when settled")
    @MainActor func committedFrameCarriesStoppingIntoComposer() throws {
        func string16(_ text: String) -> Data {
            let utf8 = Data(text.utf8)
            var out = Data()
            CoreFrameHarness.appendU16(UInt16(utf8.count), to: &out)
            out.append(utf8)
            return out
        }
        let gui = GUIState()
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: gui)
        let stopTargetPayload = string16("session-1") + string16("request-1")

        let control = AgentPromptActionButtons(state: gui.agentChatState, sendAction: { _ in })
            .environment(\.themeColors, ThemeColors())

        harness.send(
            CoreFrameHarness.keyframe(frameSeq: 1),
            to: dispatcher,
            coreOnly: CoreFrameHarness.agentChat(
                visible: true,
                status: .thinking,
                extraSections: [(0x0C, stopTargetPayload), (0x1E, Data([1]))]
            )
        )
        #expect(gui.agentChatState.stopping)
        let stoppingButtons = try control.inspect().findAll(ViewType.Button.self)
        #expect(try stoppingButtons.map { try $0.accessibilityLabel().string() } == ["Stopping..."])
        #expect(try stoppingButtons.map { try $0.isDisabled() } == [true])
        #expect(try stoppingButtons[0].find(ViewType.Text.self).string() == "Stopping...")

        harness.send(
            CoreFrameHarness.delta(frameSeq: 2, base: 1),
            to: dispatcher,
            coreOnly: CoreFrameHarness.agentChat(
                visible: true,
                status: .thinking,
                extraSections: [(0x0C, stopTargetPayload)]
            )
        )
        #expect(!gui.agentChatState.stopping)
        let activeButtons = try control.inspect().findAll(ViewType.Button.self)
        #expect(try activeButtons.map { try $0.accessibilityLabel().string() } == ["Stop"])
        #expect(try activeButtons.map { try $0.isDisabled() } == [false])
    }

    @Test("Default Send, Newline, and Normal hints are hidden below the prompt while state retains them")
    func hidesPersistentDefaultComposerHints() throws {
        let defaultHints = [
            AgentComposerHint(keys: "↩", action: "send"),
            AgentComposerHint(keys: "⌥↩", action: "new line"),
            AgentComposerHint(keys: "esc", action: "normal")
        ]
        let state = AgentChatState(prompt: "", promptMode: .insert, promptVisibleRows: 1)
        state.update(
            visible: true,
            status: .idle,
            model: "",
            thinkingLevel: "",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: nil,
            composerHints: defaultHints,
            promptFocused: true
        )

        let view = AgentPromptView(state: state, isInsertMode: true, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        #expect(try view.inspect().findAll(AgentComposerHints.self).isEmpty)
        #expect(state.composerHints == defaultHints)
        #expect(state.lastFocusedComposerIsVim == true)
    }

    @Test("Contextual active-turn hints stay visible when default hints are filtered out")
    func keepsContextualComposerHints() throws {
        let hints = [
            AgentComposerHint(keys: "⌘.", action: "stop"),
            AgentComposerHint(keys: "↩", action: "queue"),
            AgentComposerHint(keys: "⌃↩", action: "send now"),
            AgentComposerHint(keys: "⌥↩", action: "new line"),
            AgentComposerHint(keys: "esc", action: "normal")
        ]
        let state = AgentChatState(prompt: "", promptMode: .insert, promptVisibleRows: 1)
        state.update(
            visible: true,
            status: .thinking,
            model: "",
            thinkingLevel: "",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: nil,
            composerHints: hints,
            promptFocused: true
        )

        let view = AgentPromptView(state: state, isInsertMode: true, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let rendered = try #require(try view.inspect().findAll(AgentComposerHints.self).first)
        let renderedHints = try rendered.actualView().hints
        #expect(renderedHints == [
            AgentComposerHint(keys: "⌘.", action: "stop"),
            AgentComposerHint(keys: "↩", action: "queue"),
            AgentComposerHint(keys: "⌃↩", action: "send now")
        ])
    }

    @Test("Paperclip opens native attach chooser on first click and text snapshot chips remove by offer and row id")
    func paperclipAndSnapshotChips() throws {
        let state = AgentChatState(prompt: "", promptMode: .insert, promptVisibleRows: 1)
        state.update(
            visible: true, status: .idle, model: "", thinkingLevel: "",
            prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
            promptMode: .insert, promptVisibleRows: 1, promptCompletion: nil,
            draftAttachmentCount: 1, draftAttachmentOffer: 55, promptFocused: true
        )
        state.setDraftAttachmentItems([
            AgentDraftAttachmentItem(rowID: 3, kind: .file, label: "notes.txt", byteSize: 420)
        ])

        var actions: [AgentPromptView.Action] = []
        let view = AgentPromptView(state: state, isInsertMode: true, sendAction: { actions.append($0) })
            .environment(\.themeColors, ThemeColors())

        let buttons = try view.inspect().findAll(ViewType.Button.self)
        let attachButton = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Attach files" })
        try attachButton.tap()
        #expect(actions == [.attachFiles])

        let removeButton = try #require(buttons.first { (try? $0.accessibilityLabel().string()) == "Remove notes.txt text snapshot" })
        try removeButton.tap()
        #expect(actions == [.attachFiles, .removeDraftSnapshot(offer: 55, rowID: 3)])

        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(texts.contains("Text snapshot"))
        #expect(texts.contains("notes.txt"))
        #expect(texts.contains("Drop images or text files"))
    }

    @Test("Long snapshot filename truncates within a 300-point pane so Remove stays inside bounds")
    @MainActor func longSnapshotChipFitsNarrowPane() throws {
        let longName = String(repeating: "very_long_segment_", count: 4) + "notes.txt"
        #expect(longName.count > 65)
        let state = AgentChatState(prompt: "", promptMode: .insert, promptVisibleRows: 1)
        state.update(
            visible: true, status: .idle, model: "", thinkingLevel: "",
            prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
            promptMode: .insert, promptVisibleRows: 1, promptCompletion: nil,
            draftAttachmentCount: 1, draftAttachmentOffer: 55, promptFocused: true
        )
        state.setDraftAttachmentItems([
            AgentDraftAttachmentItem(rowID: 3, kind: .file, label: longName, byteSize: 420)
        ])

        let recorder = AnatomyPartRecorder()
        let content = AgentPromptView(state: state, isInsertMode: true, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
            .environment(\.anatomyPartRecorder, recorder)
            .frame(width: 300)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 220),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.display()

        let chip = try #require(recorder.frames.first { $0.name == "conversation.draftSnapshotChip" })
        let remove = try #require(recorder.frames.first { $0.name == "conversation.draftSnapshotRemove" })
        #expect(chip.frame.maxX <= 300.5)
        #expect(remove.frame.maxX <= chip.frame.maxX + 0.5)
        #expect(remove.frame.maxX <= 300.5)
    }

}
