import AppKit
import MingaCore
import MingaProtocol
import Synchronization
@testable import MingaUI
import SwiftUI
import Testing

@Suite("Agent transcript copy routing", .serialized)
@MainActor
struct AgentTranscriptCopyTests {
    @Test("Cmd+C copies the highlighted assistant transcript selection in idle and streaming chats without falling back to the editor")
    func transcriptCopyMatchesContextMenu() async throws {
        let scope = try await FocusTestApplicationScope("transcript_copy_regression")
        defer { scope.close() }

        let pasteboard = NSPasteboard.general
        let savedClipboard = PasteboardSnapshot(capturing: pasteboard)
        defer { savedClipboard.restore(to: pasteboard) }

        // Prove PasteboardSnapshot preserves non-string payloads (e.g. copied images) on an isolated pasteboard.
        let isolatedBoard = NSPasteboard.withUniqueName()
        defer { isolatedBoard.releaseGlobally() }
        let imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let imageItem = NSPasteboardItem()
        imageItem.setData(imageData, forType: .png)
        isolatedBoard.clearContents()
        isolatedBoard.writeObjects([imageItem])
        let isolatedSnapshot = PasteboardSnapshot(capturing: isolatedBoard)
        isolatedBoard.clearContents()
        isolatedBoard.setString("overwritten", forType: .string)
        isolatedSnapshot.restore(to: isolatedBoard)
        #expect(isolatedBoard.data(forType: .png) == imageData)
        #expect(isolatedBoard.string(forType: .string) == nil)

        for scenario in [Scenario.idlePlain, .streamingPlain, .idleMarkdown, .splitFileFocused] {
            try await verifyTranscriptCopy(scenario: scenario, scope: scope, pasteboard: pasteboard)
        }
    }

    @Test("Clicking back on the editor or switching to a blocking overlay ends transcript selection retention")
    func transcriptSelectionHandsOffCleanly() async throws {
        let scope = try await FocusTestApplicationScope("transcript_copy_handoff")
        defer { scope.close() }

        let fixture = try await makeFixture(scenario: .idlePlain, scope: scope)
        defer { fixture.close() }

        let targetView = try await selectTranscriptText(in: fixture)
        #expect(fixture.window.firstResponder === targetView)
        #expect(!(fixture.window.firstResponder is NSText))

        // Streaming frame / window update keeps the selection alive.
        fixture.policy.focusOwnerDidChange(Wire.FocusOwner(responder: 0, surface: 2, windowID: 1, generation: 2))
        fixture.window.update()
        #expect(fixture.window.firstResponder === targetView)

        // Clear the selection from the retention check above so every handoff iteration starts from a fresh drag.
        fixture.policy.pointerReturnedToEditor()
        #expect(fixture.window.firstResponder === fixture.editor)

        // Non-chat surfaces (editor, file tree, drawers) and blocking overlays immediately reclaim focus.
        let handoffOwners: [Wire.FocusOwner] = [
            Wire.FocusOwner(responder: 0, surface: 0, windowID: 1, generation: 3),
            Wire.FocusOwner(responder: 0, surface: 1, windowID: 1, generation: 4),
            Wire.FocusOwner(responder: 0, surface: Wire.FocusOwner.tasksSurface, windowID: 1, generation: 5),
            Wire.FocusOwner(responder: 0, surface: Wire.FocusOwner.actMenuSurface, windowID: 1, generation: 6),
            Wire.FocusOwner(responder: 0, surface: Wire.FocusOwner.promptSurface, windowID: 1, generation: 7),
        ]
        for (index, owner) in handoffOwners.enumerated() {
            fixture.policy.focusOwnerDidChange(Wire.FocusOwner(responder: 0, surface: 2, windowID: 1, generation: UInt32(10 + index)))
            #expect(fixture.window.firstResponder === fixture.editor)
            _ = try await selectTranscriptText(in: fixture)
            #expect(fixture.window.firstResponder === targetView, "selection must stay active before handoff to surface \(owner.surface)")
            fixture.policy.focusOwnerDidChange(owner)
            #expect(fixture.window.firstResponder === fixture.editor, "surface \(owner.surface) must reclaim focus from transcript selection")
        }

        // Dragging directly across the visible transcript while the file split owns focus (surface 0) keeps the selection on surface 0 updates and still releases on deliberate handoff or pointer return.
        fixture.policy.focusOwnerDidChange(Wire.FocusOwner(responder: 0, surface: 0, windowID: 1, generation: 20))
        _ = try await selectTranscriptText(in: fixture)
        #expect(fixture.window.firstResponder === targetView)
        fixture.policy.focusOwnerDidChange(Wire.FocusOwner(responder: 0, surface: 0, windowID: 1, generation: 21))
        fixture.window.update()
        #expect(fixture.window.firstResponder === targetView)
        fixture.policy.focusOwnerDidChange(Wire.FocusOwner(responder: 0, surface: 1, windowID: 1, generation: 22))
        #expect(fixture.window.firstResponder === fixture.editor, "switching from split file selection to file tree must reclaim focus")

        // Clicking back into the editor or composer returns focus to EditorNSView so editor Cmd+C works again.
        fixture.policy.focusOwnerDidChange(Wire.FocusOwner(responder: 0, surface: 2, windowID: 1, generation: 23))
        _ = try await selectTranscriptText(in: fixture)
        #expect(fixture.window.firstResponder === targetView)
        fixture.policy.pointerReturnedToEditor()
        #expect(fixture.window.firstResponder === fixture.editor)

        let encoder = ClosureOutboundActionEncoder { _ in
            Issue.record("Unexpected outbound action on transcript Copy handoff")
            return .rejected(.disconnected)
        }
        var fallbackCount = 0
        NativeMenuTextRouter.perform(
            .copy,
            encoder: encoder,
            startupResponder: nil
        ) { _ in
            fallbackCount += 1
        }
        #expect(fallbackCount == 1)
    }

    @Test("Deselecting transcript text or pressing Escape or ordinary typing keys returns focus to the editor while Cmd+C yields")
    func transcriptSelectionReleasesOnKeyAndDeselect() async throws {
        let scope = try await FocusTestApplicationScope("transcript_copy_release")
        defer { scope.close() }

        let fixture = try await makeFixture(scenario: .idlePlain, scope: scope)
        defer { fixture.close() }

        // Deselecting with a single click releases first responder back to the editor.
        let targetView = try await selectTranscriptText(in: fixture)
        #expect(fixture.window.firstResponder === targetView)
        let rect = targetView.convert(targetView.bounds, to: nil)
        let clearPoint = NSPoint(x: rect.minX + 6, y: rect.midY)
        let downTime = fixture.nextTimestamp(gap: 1.0)
        fixture.window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: clearPoint, modifierFlags: [], timestamp: downTime, windowNumber: fixture.window.windowNumber, context: nil, eventNumber: fixture.nextEventNumber(), clickCount: 1, pressure: 1)))
        fixture.window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: clearPoint, modifierFlags: [], timestamp: fixture.nextTimestamp(), windowNumber: fixture.window.windowNumber, context: nil, eventNumber: fixture.nextEventNumber(), clickCount: 1, pressure: 0)))
        fixture.window.update()
        try await Task.sleep(for: .milliseconds(30))
        #expect(fixture.window.firstResponder === fixture.editor)

        // Cmd+C (with and without Caps Lock) yields without reclaiming focus so Edit > Copy handles the selection.
        _ = try await selectTranscriptText(in: fixture)
        #expect(fixture.window.firstResponder === targetView)
        let cmdC = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
            context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8
        ))
        let cmdCCapsLock = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .capsLock],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
            context: nil, characters: "c", charactersIgnoringModifiers: "C", isARepeat: false, keyCode: 8
        ))
        for event in [cmdC, cmdCCapsLock] {
            #expect(fixture.policy.routeNativeSelectionKeyEvent(event) === event)
            #expect(fixture.window.firstResponder === targetView)
            #expect(fixture.editor.receivedKeys.isEmpty)
        }

        // Clear the selection from the Cmd+C check so every key-release iteration starts from a fresh drag.
        fixture.policy.pointerReturnedToEditor()
        #expect(fixture.window.firstResponder === fixture.editor)

        // Escape and ordinary keys (i, j, k, space) immediately return focus to the editor and forward the key event.
        let keys: [(String, UInt16)] = [("\u{1b}", 53), ("i", 34), ("j", 38), ("k", 40), (" ", 49)]
        for (chars, keyCode) in keys {
            _ = try await selectTranscriptText(in: fixture)
            #expect(fixture.window.firstResponder === targetView)
            fixture.editor.receivedKeys.removeAll()
            let keyEvent = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.window.windowNumber,
                context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode
            ))
            #expect(fixture.policy.routeNativeSelectionKeyEvent(keyEvent) == nil)
            #expect(fixture.window.firstResponder === fixture.editor)
            #expect(fixture.editor.receivedKeys.map(\.keyCode) == [keyCode])
        }
    }

    private enum Scenario {
        case idlePlain
        case streamingPlain
        case idleMarkdown
        case splitFileFocused

        var initialSurface: UInt8 {
            switch self {
            case .splitFileFocused: 0
            case .idlePlain, .streamingPlain, .idleMarkdown: 2
            }
        }
    }

    private func verifyTranscriptCopy(
        scenario: Scenario,
        scope: FocusTestApplicationScope,
        pasteboard: NSPasteboard
    ) async throws {
        let fixture = try await makeFixture(scenario: scenario, scope: scope)
        defer { fixture.close() }

        let targetView = try await selectTranscriptText(in: fixture)
        let firstResponder = try #require(fixture.window.firstResponder)
        #expect(firstResponder === targetView)
        #expect(!(firstResponder is NSText))
        #expect(!(firstResponder is NSTextView))

        // Idle window updates and streaming focus/transcript updates on the same surface must not clear the selection.
        fixture.window.update()
        fixture.policy.focusOwnerDidChange(Wire.FocusOwner(responder: 0, surface: scenario.initialSurface, windowID: 1, generation: 2))
        if scenario == .streamingPlain {
            fixture.state.seed(messages: [
                .assistant(id: 1, text: "Alpha beta gamma delta epsilon zeta eta theta"),
            ])
            for _ in 0..<5 {
                fixture.hosting.layoutSubtreeIfNeeded()
                fixture.window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(fixture.window.firstResponder === targetView)

        // Cmd+C yields from EditorFocusPolicy so it reaches Edit > Copy in both Vim and CUA modes, including with Caps Lock on.
        let cmdC = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: fixture.window.windowNumber,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))
        let cmdCCapsLock = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .capsLock],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: fixture.window.windowNumber,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "C",
            isARepeat: false,
            keyCode: 8
        ))
        #expect(EditorFocusPolicy.shouldYieldSystemCommandShortcut(cmdC))
        #expect(EditorFocusPolicy.shouldYieldSystemCommandShortcut(cmdCCapsLock))

        // Compare right-click context-menu Copy with real Cmd+C menu-equivalent dispatch from distinct clipboard seeds.
        let rect = targetView.convert(targetView.bounds, to: nil)
        let rclick = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: min(rect.maxX - 6, rect.minX + 120), y: rect.midY),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: fixture.window.windowNumber,
            context: nil,
            eventNumber: 10,
            clickCount: 1,
            pressure: 1
        ))
        let menu = try #require(targetView.menu(for: rclick))
        menu.update()
        let copyItem = try #require(menu.items.first { $0.title == "Copy" })
        let copyAction = try #require(copyItem.action)
        #expect(copyItem.isEnabled)

        pasteboard.clearContents()
        pasteboard.setString("CONTEXT-MENU-SEED", forType: .string)
        let contextOK = NSApp.sendAction(copyAction, to: copyItem.target, from: copyItem)
        #expect(contextOK)
        let contextCopied = try #require(pasteboard.string(forType: .string))
        #expect(contextCopied != "CONTEXT-MENU-SEED")
        #expect(!contextCopied.isEmpty)

        let encoderActions = Mutex<[OutboundAction]>([])
        let encoder = ClosureOutboundActionEncoder { action in
            encoderActions.withLock { $0.append(action) }
            return .rejected(.disconnected)
        }
        #expect(NativeMenuTextRouter.isAvailable(.copy, encoder: encoder, startupResponder: nil))

        let editMenu = NSMenu(title: "Edit")
        let menuTarget = CopyMenuTarget {
            NativeMenuTextRouter.perform(.copy, encoder: encoder, startupResponder: nil) { _ in
                Issue.record("Transcript Cmd+C must not fall back to the BEAM editor copy command")
            }
        }
        let editCopyItem = NSMenuItem(title: "Copy", action: #selector(CopyMenuTarget.performCopy(_:)), keyEquivalent: "c")
        editCopyItem.keyEquivalentModifierMask = .command
        editCopyItem.target = menuTarget
        editMenu.addItem(editCopyItem)

        for (label, event, seed) in [("Cmd+C", cmdC, "CMD-C-SEED"), ("Cmd+C+CapsLock", cmdCCapsLock, "CMD-C-CAPS-SEED")] {
            fixture.editor.receivedKeys.removeAll()
            pasteboard.clearContents()
            pasteboard.setString(seed, forType: .string)
            // Real event-monitor routing must yield the shortcut without reclaiming focus or calling editor.keyDown.
            #expect(fixture.policy.routeNativeSelectionKeyEvent(event) === event, "\(label) must yield")
            #expect(fixture.window.firstResponder === targetView, "\(label) must keep selection responder")
            #expect(fixture.editor.receivedKeys.isEmpty, "\(label) must not forward to editor.keyDown")
            // Dispatch through the menu key equivalent path, matching AppKit's Edit > Copy shortcut handling.
            #expect(editMenu.performKeyEquivalent(with: event), "\(label) must match Edit > Copy")
            let shortcutCopied = try #require(pasteboard.string(forType: .string))
            #expect(shortcutCopied == contextCopied, "\(label) must match context-menu Copy")
            #expect(shortcutCopied != seed)
            #expect(encoderActions.withLock { $0.isEmpty })
        }

        // Single-clicking to clear the selection releases focus back to the editor.
        let clearPoint = NSPoint(x: rect.minX + 6, y: rect.midY)
        let downTime = fixture.nextTimestamp(gap: 1.0)
        fixture.window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: clearPoint, modifierFlags: [], timestamp: downTime, windowNumber: fixture.window.windowNumber, context: nil, eventNumber: fixture.nextEventNumber(), clickCount: 1, pressure: 1)))
        fixture.window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: clearPoint, modifierFlags: [], timestamp: fixture.nextTimestamp(), windowNumber: fixture.window.windowNumber, context: nil, eventNumber: fixture.nextEventNumber(), clickCount: 1, pressure: 0)))
        fixture.window.update()
        try await Task.sleep(for: .milliseconds(30))

        #expect(fixture.window.firstResponder === fixture.editor)
        #expect(!NativeMenuTextRouter.isAvailable(.copy, encoder: nil, responder: targetView) { selector, responder in
            NSApp.target(forAction: selector, to: responder, from: nil)
        })
        pasteboard.clearContents()
        pasteboard.setString("EMPTY-SELECTION-SEED", forType: .string)
        NativeMenuTextRouter.perform(.copy, encoder: encoder, fallbackAllowed: false, startupResponder: nil) { _ in
            Issue.record("Disallowed empty-selection Copy must not fall back")
        }
        #expect(pasteboard.string(forType: .string) == "EMPTY-SELECTION-SEED")
        #expect(encoderActions.withLock { $0.isEmpty })
    }

    @Test("Multi-line drag selection across a fenced code block copies continuous lines with newlines")
    func multilineCodeBlockSelectionCopiesNewlines() async throws {
        let scope = try await FocusTestApplicationScope("multiline_code_copy")
        defer { scope.close() }

        let pasteboard = NSPasteboard.general
        let savedClipboard = PasteboardSnapshot(capturing: pasteboard)
        defer { savedClipboard.restore(to: pasteboard) }

        let state = AgentChatState()
        state.visible = true
        state.model = "claude-sonnet-4"
        state.status = .idle
        let codeBlock = Wire.AgentMarkdownBlock(
            id: 2,
            kind: .codeBlock,
            flags: 0x01,
            lines: [
                [Wire.StyledTextRun(text: "defmodule Demo do", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil)],
                [Wire.StyledTextRun(text: "  def ok, do: :ok", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil)],
                [Wire.StyledTextRun(text: "end", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil)],
            ],
            level: 0,
            indent: 0,
            ordered: false,
            ordinal: 0,
            height: 1,
            language: "elixir",
            label: "Elixir",
            targetPath: "lib/demo.ex",
            capabilityFlags: 1
        )
        state.publishTranscript(AgentTranscriptMessages(entries: [.assistantMarkdown(id: 42, blocks: [codeBlock])]), epoch: 7, truncated: false)
        state.setTranscriptFocus(entryID: 42, blockIndex: 0, railToggleEntryID: 0, railToggleGen: 0)

        let recorder = AnatomyPartRecorder()
        let root = AgentConversationList(state: state) { _ in }
            .environment(\.themeColors, ThemeColors())
            .environment(\.anatomyPartRecorder, recorder)
            .frame(width: 520, height: 320, alignment: .topLeading)
        let hosting = FirstMouseHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: 520, height: 320)
        let editor = DummyEditorView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let focusState = FocusOwnerState()
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: focusState)
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 520, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 320))
        container.addSubview(editor)
        container.addSubview(hosting)
        window.contentView = container
        policy.attach(to: window)
        policy.focusOwnerDidChange(Wire.FocusOwner(responder: 0, surface: 2, windowID: 1, generation: 1))
        window.makeKeyAndOrderFront(nil)
        try await scope.waitUntilPresented(window)
        defer {
            policy.detach()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        for _ in 0..<15 {
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }

        // Verify code-card action buttons expose anatomy parts and text.
        let copyPart = try #require(recorder.frames.first { $0.name == "agentCodeCard.copyButton" })
        let applyPart = try #require(recorder.frames.first { $0.name == "agentCodeCard.applyButton" })
        #expect(copyPart.text == "Copy")
        #expect(applyPart.text == "Apply")

        // Drag from top line to bottom line of the single multi-line code text view and verify Cmd+C copies all 3 lines.
        let codeTextView = try #require(collectViews(in: hosting).first {
            let rect = $0.convert($0.bounds, to: nil)
            return $0.responds(to: #selector(NSText.copy(_:))) && rect.width > 80 && rect.height > 30
        })
        let rect = codeTextView.convert(codeTextView.bounds, to: nil)
        let start = NSPoint(x: rect.minX + 2, y: rect.maxY - 6)
        let end = NSPoint(x: rect.maxX - 2, y: rect.minY + 6)
        let downTime = ProcessInfo.processInfo.systemUptime
        window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: start, modifierFlags: [], timestamp: downTime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: end, modifierFlags: [], timestamp: downTime + 0.02, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)))
        window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: end, modifierFlags: [], timestamp: downTime + 0.04, windowNumber: window.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 0)))
        try await Task.sleep(for: .milliseconds(50))

        pasteboard.clearContents()
        pasteboard.setString("MULTILINE-SEED", forType: .string)
        let ok = NSApp.sendAction(#selector(NSText.copy(_:)), to: codeTextView, from: nil)
        #expect(ok)
        let copied = try #require(pasteboard.string(forType: .string))
        #expect(copied.contains("defmodule Demo do"), "got: \(String(reflecting: copied))")
        #expect(copied.contains("\n"), "multi-line drag must copy newline-separated lines, got: \(String(reflecting: copied))")
        #expect(copied.contains("end"), "got: \(String(reflecting: copied))")
    }

    private func makeFixture(scenario: Scenario, scope: FocusTestApplicationScope) async throws -> Fixture {
        let state = AgentChatState()
        state.visible = true
        state.model = "claude-sonnet-4"
        state.status = scenario == .streamingPlain ? .thinking : .idle
        switch scenario {
        case .idlePlain, .streamingPlain, .splitFileFocused:
            state.seed(messages: [
                .assistant(id: 1, text: "Alpha beta gamma delta epsilon zeta"),
            ])
        case .idleMarkdown:
            state.seed(messages: [
                .assistantMarkdown(id: 1, blocks: [
                    Wire.AgentMarkdownBlock(
                        id: 1,
                        kind: .paragraph,
                        flags: 0x01,
                        lines: [[
                            Wire.StyledTextRun(text: "Alpha beta gamma delta ", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil),
                            Wire.StyledTextRun(text: "inline_cmd", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: true, linkURL: nil),
                            Wire.StyledTextRun(text: " epsilon zeta", fgR: 0, fgG: 0, fgB: 0, bgR: 0, bgG: 0, bgB: 0, bold: false, italic: false, underline: false, code: false, linkURL: nil),
                        ]],
                        level: 0,
                        indent: 0,
                        ordered: false,
                        ordinal: 0,
                        height: 1,
                        language: "",
                        label: "",
                        targetPath: "",
                        capabilityFlags: 0
                    )
                ])
            ])
        }

        let root = AgentConversationList(state: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
            .frame(width: 480, height: 240, alignment: .topLeading)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: 480, height: 240)
        let editor = DummyEditorView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        let focusState = FocusOwnerState()
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: focusState)

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        container.addSubview(editor)
        container.addSubview(hosting)
        window.contentView = container
        policy.attach(to: window)
        policy.focusOwnerDidChange(Wire.FocusOwner(responder: 0, surface: scenario.initialSurface, windowID: 1, generation: 1))
        window.makeKeyAndOrderFront(nil)
        try await scope.waitUntilPresented(window)
        for _ in 0..<15 {
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        return Fixture(state: state, hosting: hosting, editor: editor, policy: policy, window: window)
    }

    private func selectTranscriptText(in fixture: Fixture) async throws -> NSView {
        let targetView = try #require(collectViews(in: fixture.hosting).first {
            let rect = $0.convert($0.bounds, to: nil)
            return $0.responds(to: #selector(NSText.copy(_:))) && rect.width > 40 && rect.height > 8
        })
        let rect = targetView.convert(targetView.bounds, to: nil)
        let start = NSPoint(x: rect.minX + 6, y: rect.midY)
        let end = NSPoint(x: min(rect.maxX - 6, rect.minX + 120), y: rect.midY)
        let downTime = fixture.nextTimestamp(gap: 1.0)
        fixture.window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: start, modifierFlags: [], timestamp: downTime, windowNumber: fixture.window.windowNumber, context: nil, eventNumber: fixture.nextEventNumber(), clickCount: 1, pressure: 1)))
        fixture.window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: end, modifierFlags: [], timestamp: fixture.nextTimestamp(), windowNumber: fixture.window.windowNumber, context: nil, eventNumber: fixture.nextEventNumber(), clickCount: 1, pressure: 1)))
        fixture.window.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: end, modifierFlags: [], timestamp: fixture.nextTimestamp(), windowNumber: fixture.window.windowNumber, context: nil, eventNumber: fixture.nextEventNumber(), clickCount: 1, pressure: 0)))
        try await Task.sleep(for: .milliseconds(50))
        return targetView
    }

    private func collectViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { collectViews(in: $0) }
    }

    @MainActor
    private final class Fixture {
        let state: AgentChatState
        let hosting: NSView
        let editor: DummyEditorView
        let policy: EditorFocusPolicy
        let window: NSWindow
        private var eventNumber = 0
        private var lastTimestamp = ProcessInfo.processInfo.systemUptime

        init(state: AgentChatState, hosting: NSView, editor: DummyEditorView, policy: EditorFocusPolicy, window: NSWindow) {
            self.state = state
            self.hosting = hosting
            self.editor = editor
            self.policy = policy
            self.window = window
        }

        func nextEventNumber() -> Int {
            eventNumber += 1
            return eventNumber
        }

        func nextTimestamp(gap: TimeInterval = 0.02) -> TimeInterval {
            lastTimestamp = max(lastTimestamp + gap, ProcessInfo.processInfo.systemUptime)
            return lastTimestamp
        }

        func close() {
            policy.detach()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
    }

    private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class DummyEditorView: NSView {
        var receivedKeys: [NSEvent] = []
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            receivedKeys.append(event)
        }
    }

    @MainActor
    private final class CopyMenuTarget: NSObject {
        private let action: @MainActor () -> Void

        init(action: @escaping @MainActor () -> Void) {
            self.action = action
        }

        @objc func performCopy(_ sender: Any?) {
            action()
        }
    }

    private struct PasteboardSnapshot {
        private let items: [[(NSPasteboard.PasteboardType, Data)]]

        init(capturing pasteboard: NSPasteboard) {
            items = (pasteboard.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in
                    guard let data = item.data(forType: type) else { return nil }
                    return (type, data)
                }
            }
        }

        func restore(to pasteboard: NSPasteboard) {
            pasteboard.clearContents()
            guard !items.isEmpty else { return }
            let restored = items.compactMap { entries -> NSPasteboardItem? in
                guard !entries.isEmpty else { return nil }
                let item = NSPasteboardItem()
                for (type, data) in entries {
                    item.setData(data, forType: type)
                }
                return item
            }
            guard !restored.isEmpty else { return }
            pasteboard.writeObjects(restored)
        }
    }
}
