/// Protocol encoder, frontend action composition, resize, and PortLogger tests.

import MingaCore
import MingaUI
import Testing
import AppKit
import UserNotifications
import Foundation
import QuartzCore
import os
import MingaProtocol

@Suite("Protocol Encoder")
struct ProtocolEncoderTests {
    // Encoder writes to stdout, so we test the binary layout indirectly
    // by verifying the ready event structure.
    @Test("Ready event has correct size")
    func readyEventSize() {
        // The ready payload is 29 bytes in capability format 2:
        // opcode:1, cols:2, rows:2, caps_version:1, caps_len:1, fields:20, protocol:2
        // Total frame: 4 (length prefix) + 29 = 33 bytes.
        // We can't easily capture stdout in tests, but we verify the
        // constants are correct.
        #expect(CAPS_VERSION == 2)
        #expect(FRONTEND_NATIVE_GUI == 1)
        #expect(COLOR_RGB == 2)
        #expect(SEMANTIC_UI_ENABLED == 1)
    }

    @Test("Paste event opcode matches protocol constant")
    func pasteEventOpcode() {
        #expect(OP_PASTE_EVENT == 0x06)
    }
}

@Suite("Frontend Action Composition")
struct FrontendActionCompositionTests {
    @Test("consumer actions map semantic values at composition")
    func consumerActionsMapAtComposition() {
        #expect(FrontendActionComposition.outbound(AgentChatView.Action.agentToolToggle(messageID: 9)) == .agentToolToggle(messageID: 9))
        #expect(FrontendActionComposition.outbound(NotificationCenterView.Action.invoke(id: "build", actionID: "retry")) == .notificationAction(id: "build", actionID: "retry"))
        let gitTarget = GitStatusEntryTarget(panelID: 41, path: "lib/a.ex", section: 2)
        #expect(FrontendActionComposition.outbound(GitStatusView.Action.openDiff(gitTarget)) == .gitOpenDiff(gitTarget))
        #expect(FrontendActionComposition.outbound(GitStatusView.Action.discardFile(gitTarget)) == .gitDiscardFile(gitTarget))
        #expect(FrontendActionComposition.outbound(GitStatusView.Action.copyPath(gitTarget)) == .executeCommand(name: "copy_git_path:41:2:lib/a.ex"))
        #expect(FrontendActionComposition.outbound(SettingsView.Action.update(key: "editor.font_size", value: .int(15))) == .configUpdate(key: "editor.font_size", value: .int(15)))
        #expect(FrontendActionComposition.outbound(FrontendExtensionViewContext.Action.invoke(extensionID: "outline", action: "open", payload: Data([1, 2]))) == .extensionAction(extensionID: "outline", action: "open", payload: Data([1, 2])))
        #expect(FrontendActionComposition.outbound(CompletionOverlay.Action.select(generation: 7, itemID: "cmp-1")) == .semanticItemActivate(surface: .completion, intent: 1, generation: 7, itemID: Data("cmp-1".utf8)))
        #expect(FrontendActionComposition.outbound(PickerOverlay.Action.activateItem(generation: 8, activationID: 42)) == .semanticItemActivate(surface: .picker, intent: 1, generation: 8, itemID: Data([0, 0, 0, 42])))
        #expect(FrontendActionComposition.outbound(MinibufferView.Action.select(generation: 17, itemID: "write")) == .semanticItemActivate(surface: .commandCompletion, intent: 1, generation: 17, itemID: Data("write".utf8)))
        #expect(FrontendActionComposition.outbound(EditTimelineView.Action.navigate(generation: 18, entryID: "path:call")) == .semanticItemActivate(surface: .timeline, intent: 1, generation: 18, itemID: Data("path:call".utf8)))
        #expect(FrontendActionComposition.outbound(FileTreeHeaderView.Action.newFile(generation: 19, parentID: "")) == .semanticItemActivate(surface: .fileTree, intent: 7, generation: 19, itemID: Data()))
        #expect(FrontendActionComposition.outbound(FileTreeHeaderView.Action.newFolder(generation: 19, parentID: "")) == .semanticItemActivate(surface: .fileTree, intent: 8, generation: 19, itemID: Data()))
        #expect(FrontendActionComposition.outbound(FileTreeView.Action.semantic(intent: .newFile, generation: 20, itemID: "parent")) == .semanticItemActivate(surface: .fileTree, intent: 7, generation: 20, itemID: Data("parent".utf8)))
        #expect(FrontendActionComposition.outbound(FileTreeView.Action.semantic(intent: .newFolder, generation: 20, itemID: "parent")) == .semanticItemActivate(surface: .fileTree, intent: 8, generation: 20, itemID: Data("parent".utf8)))
    }

    @Test("settings handler is absent without a transport")
    @MainActor func settingsHandlerIsAbsentWithoutTransport() {
        switch FrontendActionComposition.settingsHandler(encoder: nil) {
        case nil: break
        case .some: Issue.record("Settings actions must be unavailable without a transport")
        }
    }
}

@Suite("Paste Event Encoder")
struct PasteEventEncoderTests {
    @Test("sendPasteEvent records call with correct text")
    func sendPasteBasic() {
        let spy = SpyEncoder()
        spy.send(.paste("hello\nworld\nline 3"))
        #expect(spy.pasteCalls.count == 1)
        #expect(spy.pasteCalls[0].text == "hello\nworld\nline 3")
    }

    @Test("sendPasteEvent with empty text")
    func sendPasteEmpty() {
        let spy = SpyEncoder()
        spy.send(.paste(""))
        #expect(spy.pasteCalls.count == 1)
        #expect(spy.pasteCalls[0].text == "")
    }

    @Test("sendPasteEvent with unicode text")
    func sendPasteUnicode() {
        let spy = SpyEncoder()
        let text = "こんにちは\n🎉 emoji\n中文"
        spy.send(.paste(text))
        #expect(spy.pasteCalls.count == 1)
        #expect(spy.pasteCalls[0].text == text)
    }

    @Test("sendPasteEvent with single line")
    func sendPasteSingleLine() {
        let spy = SpyEncoder()
        spy.send(.paste("just one line"))
        #expect(spy.pasteCalls.count == 1)
        #expect(spy.pasteCalls[0].text == "just one line")
    }

    @Test("multiple paste events accumulate correctly")
    func sendPasteMultiple() {
        let spy = SpyEncoder()
        spy.send(.paste("first paste\nwith lines"))
        spy.send(.paste("second paste"))
        #expect(spy.pasteCalls.count == 2)
        #expect(spy.pasteCalls[0].text == "first paste\nwith lines")
        #expect(spy.pasteCalls[1].text == "second paste")
    }
}

// MARK: - Spy encoder for testing resize behavior

/// Spy that records all OutboundActionEncoding calls for test assertions.
///
/// Uses OSAllocatedUnfairLock so it satisfies Sendable without @unchecked.
/// Every call records the canonical action value used by production.
final class SpyEncoder: OutboundActionEncoding, Sendable {
    enum LifecycleCall: Equatable, Sendable {
        case ready
        case resize
    }

    struct Resize: Sendable { let cols: UInt16; let rows: UInt16; var textInset: UInt8 = 0 }
    struct Ready: Sendable { let cols: UInt16; let rows: UInt16; var textInset: UInt8 = 0; var managerEpoch: UInt64? }
    struct Log: Sendable { let level: UInt8; let message: String }
    struct Paste: Sendable { let text: String }
    struct KeyPress: Sendable { let codepoint: UInt32; let modifiers: UInt8 }
    struct PickerQuery: Sendable, Equatable { let generation: UInt32; let editSeq: UInt32; let text: String }
    struct SearchQuery: Sendable, Equatable { let sessionID: UInt32; let editSeq: UInt32; let query: String; let flags: UInt8 }
    struct MouseEvent: Sendable { let row: Int16; let col: Int16; let button: UInt8; let modifiers: UInt8; let eventType: UInt8; let clickCount: UInt8 }

    private let state = OSAllocatedUnfairLock(initialState: State())

    struct State: Sendable {
        var actions: [OutboundAction] = []
        var resizeCalls: [Resize] = []
        var readyCalls: [Ready] = []
        var lifecycleCalls: [LifecycleCall] = []
        var logCalls: [Log] = []
        var pasteCalls: [Paste] = []
        var keyPressCalls: [KeyPress] = []
        var pickerQueryCalls: [PickerQuery] = []
        var searchQueryCalls: [SearchQuery] = []
        var mouseEventCalls: [MouseEvent] = []
    }

    var resizeCalls: [Resize] { state.withLock { $0.resizeCalls } }
    var readyCalls: [Ready] { state.withLock { $0.readyCalls } }
    var lifecycleCalls: [LifecycleCall] { state.withLock { $0.lifecycleCalls } }
    var logCalls: [Log] { state.withLock { $0.logCalls } }
    var pasteCalls: [Paste] { state.withLock { $0.pasteCalls } }
    var keyPressCalls: [KeyPress] { state.withLock { $0.keyPressCalls } }
    var pickerQueryCalls: [PickerQuery] { state.withLock { $0.pickerQueryCalls } }
    var searchQueryCalls: [SearchQuery] { state.withLock { $0.searchQueryCalls } }
    var mouseEventCalls: [MouseEvent] { state.withLock { $0.mouseEventCalls } }
    var actions: [OutboundAction] { state.withLock { $0.actions } }

    @discardableResult
    func send(_ action: OutboundAction) -> OutboundActionResult {
        state.withLock {
            $0.actions.append(action)
            switch action {
            case .ready(let cols, let rows, let textInset, let managerEpoch):
                $0.readyCalls.append(Ready(cols: cols, rows: rows, textInset: textInset, managerEpoch: managerEpoch))
                $0.lifecycleCalls.append(.ready)
            case .resize(let cols, let rows, let textInset):
                $0.resizeCalls.append(Resize(cols: cols, rows: rows, textInset: textInset))
                $0.lifecycleCalls.append(.resize)
            case .log(let level, let message):
                $0.logCalls.append(Log(level: level, message: message))
            case .paste(let text):
                $0.pasteCalls.append(Paste(text: text))
            case .keyPress(let codepoint, let modifiers, _, _):
                $0.keyPressCalls.append(KeyPress(codepoint: codepoint, modifiers: modifiers))
            case .pickerQueryChanged(let generation, let editSequence, let text):
                $0.pickerQueryCalls.append(PickerQuery(generation: generation, editSeq: editSequence, text: text))
            case .searchQuery(let sessionID, let editSequence, let query, let flags):
                $0.searchQueryCalls.append(SearchQuery(sessionID: sessionID, editSeq: editSequence, query: query, flags: flags))
            case .mouse(let row, let column, let button, let modifiers, let eventType, let clickCount):
                $0.mouseEventCalls.append(MouseEvent(row: row, col: column, button: button, modifiers: modifiers, eventType: eventType, clickCount: clickCount))
            default:
                break
            }
        }
        return .accepted
    }

}

@Suite("EditorNSView Resize")
struct EditorNSViewResizeTests {
    /// Helper to create an EditorNSView with CoreText renderer.
    @MainActor private func makeView(spy: SpyEncoder, cols: UInt16 = 80, rows: UInt16 = 24, scale: CGFloat = 1.0) -> EditorNSView? {
        let fm = FontManager(name: "Menlo", size: 13.0, scale: scale)
        let guiState = GUIState()
        let disp = CommandDispatcher(cols: cols, rows: rows, guiState: guiState)
        guard let ctRenderer = CoreTextMetalRenderer() else { return nil }
        ctRenderer.setupRenderers(fontManager: fm)
        return EditorNSView(encoder: spy, dispatcher: disp,
                            coreTextRenderer: ctRenderer, fontManager: fm)
    }

    @Test("a Manager probe before valid geometry waits and uses only the latest epoch")
    @MainActor func managerReadyWaitsForGeometry() throws {
        let spy = SpyEncoder()
        let view = try #require(makeView(spy: spy))
        view.setFrameSize(.zero)
        view.replaceConnection(encoder: spy)
        view.announceManagerReady(epoch: 8)
        view.announceManagerReady(epoch: 9)
        #expect(spy.readyCalls.isEmpty)

        view.setFrameSize(NSSize(width: 800, height: 620))
        let ready = try #require(spy.readyCalls.last)
        #expect(spy.readyCalls.count == 1)
        #expect(ready.managerEpoch == 9)
        #expect(ready.cols == view.dispatcher.frameState.cols)
        #expect(ready.rows == view.dispatcher.frameState.rows)

        view.announceManagerReady(epoch: 10)
        #expect(spy.readyCalls.count == 2)
        #expect(spy.readyCalls.last?.managerEpoch == 10)
    }

    @Test("setFrameSize sends resize when cell dimensions change")
    @MainActor func setFrameSizeSendsResize() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let face = view.fontManager.primary

        let newWidth = CGFloat(face.cellWidth) * 100
        let newHeight = CGFloat(face.cellHeight) * 40
        view.setFrameSize(NSSize(width: newWidth, height: newHeight))

        #expect(spy.resizeCalls.count == 1)
        #expect(spy.resizeCalls[0].cols == 100)
        #expect(spy.resizeCalls[0].rows == 40)
        #expect(view.dispatcher.frameState.cols == 100)
        #expect(view.dispatcher.frameState.rows == 40)
    }

    @Test("setFrameSize does not send resize when dimensions unchanged")
    @MainActor func setFrameSizeNoResizeWhenSame() throws {
        let spy = SpyEncoder()
        let face = FontFace(name: "Menlo", size: 13.0, scale: 1.0)
        let cols = UInt16(800 / CGFloat(face.cellWidth))
        let rows = UInt16(600 / CGFloat(face.cellHeight))
        guard let view = makeView(spy: spy, cols: cols, rows: rows) else { return }

        view.setFrameSize(NSSize(width: CGFloat(cols) * CGFloat(face.cellWidth),
                                  height: CGFloat(rows) * CGFloat(face.cellHeight)))

        #expect(spy.resizeCalls.isEmpty)
    }

    @Test("setFrameSize clamps to minimum 1x1")
    @MainActor func setFrameSizeClampsMinimum() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        view.setFrameSize(NSSize(width: 1, height: 1))

        #expect(spy.resizeCalls.count == 1)
        #expect(spy.resizeCalls[0].cols >= 1)
        #expect(spy.resizeCalls[0].rows >= 1)
        #expect(view.dispatcher.frameState.cols >= 1)
        #expect(view.dispatcher.frameState.rows >= 1)
    }

    @Test("font transition reads manager metrics for resizing and IME geometry")
    @MainActor func fontTransitionUsesManagerMetrics() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let manager = view.fontManager
        let initialPrimary = manager.primary
        let initialCellWidth = view.cellWidth
        view.setFrameSize(NSSize(width: initialCellWidth * 80, height: view.cellHeight * 24))
        let initialIMERect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)

        let update = manager.setPrimaryFont(FontManager.Configuration(
            family: "Menlo",
            size: 20,
            scale: manager.scale,
            ligatures: false,
            weight: 5
        ))
        view.coreTextRenderer.setupRenderers(fontManager: manager)
        view.fontConfigurationChanged(metricsChanged: update.metricsChanged)

        let updatedIMERect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        #expect(manager.primary !== initialPrimary)
        #expect(view.cellWidth == manager.primary.cellWidth)
        #expect(view.cellHeight == CGFloat(manager.primary.cellHeight))
        #expect(updatedIMERect.width == view.cellWidth)
        #expect(updatedIMERect.height == view.cellHeight)
        #expect(updatedIMERect.width > initialIMERect.width)
        #expect(spy.readyCalls.count == 1)
        #expect(spy.resizeCalls.count == 1)
        #expect(spy.lifecycleCalls == [.ready, .resize])
        #expect(spy.resizeCalls[0].cols < spy.readyCalls[0].cols)
        #expect(spy.resizeCalls[0].rows < spy.readyCalls[0].rows)
    }

    @Test("scale transition preserves ready then resize emission and manager identity")
    @MainActor func scaleTransitionPreservesEmissionPath() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy, scale: 1.0) else { return }
        let manager = view.fontManager
        view.setFrameSize(NSSize(width: view.cellWidth * 80, height: view.cellHeight * 24))

        view.onScaleFactorChanged = { newScale in
            let update = manager.setPrimaryFont(manager.configuration.withScale(newScale))
            view.coreTextRenderer.setupRenderers(fontManager: manager)
            view.fontConfigurationChanged(metricsChanged: update.metricsChanged)
        }
        view.displayConfigurationChanged(newScale: 2.0)

        #expect(manager.scale == 2.0)
        #expect(view.fontManager === manager)
        #expect(manager.primaryConstructionCount == 2)
        #expect(spy.readyCalls.count == 1)
        #expect(spy.resizeCalls.count == 1)
        #expect(spy.lifecycleCalls == [.ready, .resize])
        #expect(spy.resizeCalls[0].cols == spy.readyCalls[0].cols)
        #expect(spy.resizeCalls[0].rows == spy.readyCalls[0].rows)
    }

    @Test("viewDidMoveToWindow corrects initial scale mismatch without sending ready early")
    @MainActor func viewDidMoveToWindowCorrectsInitialScaleMismatch() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy, scale: 0.5) else { return }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        var callbackScale: CGFloat?
        view.onScaleFactorChanged = { newScale in
            callbackScale = newScale
        }

        window.contentView = view
        defer { window.contentView = nil }

        let expectedScale = window.backingScaleFactor
        #expect(callbackScale == expectedScale)
        #expect((view.layer as? CAMetalLayer)?.contentsScale == expectedScale)
        #expect(spy.readyCalls.isEmpty)
    }

    @Test("viewDidChangeBackingProperties calls scale callback when scale differs")
    @MainActor func backingPropertyChangeCallsScaleCallback() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy, scale: 0.5) else { return }
        view.setFrameSize(NSSize(width: 400, height: 300))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        defer { window.contentView = nil }

        var callbackScale: CGFloat?
        view.onScaleFactorChanged = { newScale in
            callbackScale = newScale
        }

        let expectedScale = window.backingScaleFactor
        view.viewDidChangeBackingProperties()

        #expect(callbackScale == expectedScale)
        #expect((view.layer as? CAMetalLayer)?.contentsScale == expectedScale)
    }
}

@Suite("PortLogger", .serialized)
struct PortLoggerTests {
    @Test("startup diagnostics survive disconnected admission without leaking private details or replaying")
    func startupDiagnostics() {
        let spy = SpyEncoder()
        let replacement = SpyEncoder()
        let logger = Logger(subsystem: PortLogger.subsystem, category: "Startup")
        let message = "startup-diagnostic-\(UUID())"
        PortLogger.clearEncoder()
        defer { PortLogger.clearEncoder() }

        PortLogger.report(.warning, message, to: logger, privateDetail: "/private/diagnostic-path")
        let disconnected = ClosureOutboundActionEncoder { _ in .rejected(.disconnected) }
        PortLogger.setup(encoder: disconnected)
        PortLogger.setup(encoder: spy)
        PortLogger.clearEncoder(disconnected)
        let liveMessage = "\(message)-still-connected"
        PortLogger.info(liveMessage)
        PortLogger.clearEncoder(spy)
        PortLogger.setup(encoder: replacement)

        let entries = spy.logCalls.filter { $0.message.contains(message) }
        #expect(entries.map(\.message) == [message, liveMessage])
        #expect(entries.map(\.level) == [LOG_LEVEL_WARN, LOG_LEVEL_INFO])
        #expect(!replacement.logCalls.contains { $0.message.contains(message) })
    }

    @Test("all log levels are sent with the correct level byte")
    func logLevels() {
        let spy = SpyEncoder()
        PortLogger.setup(encoder: spy)
        defer { PortLogger.clearEncoder() }
        let tag = "log-level-\(UUID())"

        PortLogger.error("\(tag)-error")
        PortLogger.warn("\(tag)-warning")
        PortLogger.info("\(tag)-info")
        PortLogger.debug("\(tag)-debug")

        let entries = spy.logCalls.filter { $0.message.hasPrefix(tag) }
        #expect(entries.map(\.level) == [LOG_LEVEL_ERR, LOG_LEVEL_WARN, LOG_LEVEL_INFO, LOG_LEVEL_DEBUG])
    }

    @Test("sendLog binary layout matches Zig encodeLogMessage")
    func logBinaryLayout() {
        // Verify the real ProtocolEncoder produces the right binary.
        // We can't capture stdout easily, but we can verify the
        // constants match the Zig protocol.
        #expect(OP_LOG_MESSAGE == 0x60)
        #expect(LOG_LEVEL_ERR == 0)
        #expect(LOG_LEVEL_WARN == 1)
        #expect(LOG_LEVEL_INFO == 2)
        #expect(LOG_LEVEL_DEBUG == 3)
    }
}

@Suite("Drawer State and Desktop Notification Protocol")
struct DrawerAndNotificationProtocolTests {
    private func appendWireU32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private func appendWireU64(_ data: inout Data, _ value: UInt64) {
        data.append(UInt8((value >> 56) & 0xFF))
        data.append(UInt8((value >> 48) & 0xFF))
        data.append(UInt8((value >> 40) & 0xFF))
        data.append(UInt8((value >> 32) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private func appendWireString16(_ data: inout Data, _ text: String) {
        let bytes = Array(text.utf8.prefix(Int(UInt16.max)))
        data.append(UInt8((bytes.count >> 8) & 0xFF))
        data.append(UInt8(bytes.count & 0xFF))
        data.append(contentsOf: bytes)
    }

    @Test("Diagnostics metadata keeps rows only for the same offered publication")
    @MainActor func decodeDiagnosticsDrawer() throws {
        func packet(offer: UInt64, focused: Bool, message: String?) -> Data {
            var payload = Data()
            appendWireU64(&payload, offer)
            payload.append(focused ? 1 : 0)
            appendWireU64(&payload, 45)
            appendWireString16(&payload, "Diagnostics")
            // Zero hints followed by the empty-list fields when no empty state is shown.
            payload.append(Data(repeating: 0, count: 8))
            payload.append(message == nil ? 0 : 1)
            appendWireU32(&payload, message == nil ? 0 : 1)
            if let message {
                appendWireU64(&payload, 45)
                payload.append(1)
                appendWireU32(&payload, UInt32(message.utf8.count))
                payload.append(contentsOf: message.utf8)
                appendWireString16(&payload, "7:4")
                appendWireU32(&payload, 0)
            }
            var result = Data([OP_GUI_DIAGNOSTICS_DRAWER])
            appendWireU32(&result, UInt32(payload.count))
            result.append(payload)
            return result
        }

        let state = DiagnosticsDrawerState()
        for (offer, focused, message) in [
            (UInt64(96), true, "Undefined function"),
            (UInt64(96), false, nil),
            (UInt64(97), true, nil)
        ] {
            let bytes = packet(offer: offer, focused: focused, message: message)
            let (command, consumed) = try decodeCommand(data: bytes, offset: 0)
            #expect(consumed == bytes.count)
            guard case .guiDiagnosticsDrawer(let drawer) = command else {
                Issue.record("Expected Diagnostics drawer packet")
                return
            }
            state.update(drawer)
        }
        #expect(state.drawer.offer == 96)
        #expect(!state.drawer.focused)
        #expect(state.drawer.rows.map(\.message) == ["Undefined function"])
    }

    @Test("Quickfix metadata keeps rows only for the same list and numbers rows from one")
    @MainActor func decodeQuickfixDrawer() throws {
        func packet(offer: UInt64, focused: Bool, selected: UInt32, rows: [(String, String)]?) -> Data {
            var payload = Data()
            appendWireU64(&payload, offer)
            payload.append(focused ? 1 : 0)
            appendWireU32(&payload, selected)
            appendWireU32(&payload, 2)
            appendWireString16(&payload, "Quickfix 2 · from :Minga review")
            payload.append(0)
            payload.append(rows == nil ? 0 : 1)
            appendWireU32(&payload, UInt32(rows?.count ?? 0))
            for (location, text) in rows ?? [] {
                appendWireString16(&payload, location)
                appendWireU32(&payload, UInt32(text.utf8.count))
                payload.append(contentsOf: text.utf8)
            }
            var result = Data([OP_GUI_QUICKFIX_DRAWER])
            appendWireU32(&result, UInt32(payload.count))
            result.append(payload)
            return result
        }

        let state = QuickfixDrawerState()
        for (offer, focused, selected, rows) in [
            (UInt64(31), true, UInt32(1), [("lib/a.ex:4", "Minga change"), ("lib/b.ex:9", "")]),
            (UInt64(31), false, UInt32(2), nil),
            (UInt64(32), true, UInt32(1), nil)
        ] {
            let bytes = packet(offer: offer, focused: focused, selected: selected, rows: rows)
            let (command, consumed) = try decodeCommand(data: bytes, offset: 0)
            #expect(consumed == bytes.count)
            guard case .guiQuickfixDrawer(let drawer) = command else {
                Issue.record("Expected quickfix drawer packet")
                return
            }
            state.update(drawer)
        }
        #expect(state.drawer.offer == 31)
        #expect(!state.drawer.focused)
        #expect(state.drawer.selectedID == 2)
        #expect(state.drawer.currentID == 2)
        #expect(state.drawer.rows.map(\.id) == [1, 2])
        #expect(state.drawer.rows.map(\.location) == ["lib/a.ex:4", "lib/b.ex:9"])
    }

    @Test("A notification identifier names its alert, and only Minga's")
    func notificationIdentifierRoundTrip() throws {
        let id = try #require(UUID(uuidString: "01020304-0506-0708-090A-0B0C0D0E0F10"))
        #expect(DesktopAgentNotifications.alert(fromIdentifier: DesktopAgentNotifications.identifier(id)) == id)
        #expect(DesktopAgentNotifications.alert(fromIdentifier: "agent-approval-\(id.uuidString)") == nil)
        #expect(DesktopAgentNotifications.alert(fromIdentifier: "agent-needs-you-not-a-uuid") == nil)
    }

    @Test("A click on a needs-you notification opens its alert; other responses do not")
    func notificationClickOpensItsAlert() throws {
        let id = try #require(UUID(uuidString: "01020304-0506-0708-090A-0B0C0D0E0F10"))
        let alert = DesktopAgentNotifications.identifier(id)
        let click = UNNotificationDefaultActionIdentifier

        #expect(DesktopAgentNotifications.click(actionIdentifier: click, requestIdentifier: alert) == .openAlert(id))
        #expect(DesktopAgentNotifications.click(actionIdentifier: click, requestIdentifier: "other") == .openEditor)
        #expect(
            DesktopAgentNotifications.click(
                actionIdentifier: UNNotificationDismissActionIdentifier, requestIdentifier: alert
            ) == .ignore
        )
    }

    @Test("The Dock badge shows the needs-you count only in the background")
    func attentionBadge() {
        var attention = AgentAttention()
        attention.count(2)
        #expect(attention.badgeLabel == nil) // in front
        attention.activation(false)
        #expect(attention.badgeLabel == "2")
        attention.count(0)
        #expect(attention.badgeLabel == nil)
        attention.count(1)
        attention.activation(true)
        #expect(attention.badgeLabel == nil) // coming to the front clears it
    }

    @Test("An alert bounces the Dock icon only while Minga is in the background")
    func attentionBounce() {
        var attention = AgentAttention()
        #expect(!attention.bounces)
        attention.activation(false)
        #expect(attention.bounces)
    }

    @Test("A refused permission logs one line, later alerts stay silent and do not ask again, and the badge still shows")
    func attentionRefusal() {
        var attention = AgentAttention()
        attention.activation(false)
        attention.count(1)
        #expect(attention.asksForAuthorization)

        #expect(attention.authorized(false) != nil)
        #expect(!attention.asksForAuthorization)
        #expect(!attention.posts)
        #expect(attention.authorized(false) == nil)
        #expect(attention.badgeLabel == "1")
    }
}
