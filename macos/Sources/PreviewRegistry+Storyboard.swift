/// The macOS half of the storyboard renderer (#4036).
///
/// The storyboard factory records every packet the BEAM sends while it drives a scenario (test/support/storyboard/render.ex).
/// This mode replays each transcript through the shared Rust core and CommandDispatcher, hosts the production ContentView in a window of the transcript's size, and writes:
///   - `<output>.png`: the window as the compositor draws it, Metal editor included (ScreenCaptureKit);
///   - `<output>.json`: every anatomy part the chrome tagged (`View.anatomyPart`) and the AppKit accessibility tree
///     (the Metal editor's text area), with frames in window points.
/// The JSON is the macOS baseline that design/tools/storyboard/renders.py diffs; the PNG is for the storyboard page and visual review.
///
/// Run it through `scripts/storyboard render-macos`, which builds PreviewHost and passes `PREVIEW_VIEW=Storyboard` and `PREVIEW_STORYBOARD_JOBS`.

import AppKit
import MingaCore
import MingaProtocol
import MingaRustCore
import ScreenCaptureKit
import os
import MingaUI
import SwiftUI
import Vision

@MainActor
enum StoryboardCapture {
    // A canonical aperture may exceed the hosted display. Position the modeline on-screen without resizing it.
    private final class TooltipWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private struct NativeTooltip {
        static let text = "1 agent needs you · SPC a l"

        let png: Data
        let frame: CGRect
    }

    private struct ScreenWindow {
        let alpha: Double?
    }

    /// One capture: a transcript in, a PNG and an export out (`output` has no extension).
    struct Job: Decodable {
        let transcript: String
        let output: String
    }

    private struct Transcript: Decodable {
        struct Window: Decodable {
            let width: Int
            let height: Int
        }

        /// The composer fit the transcript was laid out in, when the scenario shows a conversation.
        struct PromptFit: Decodable {
            let cols: Int
            let rows: Int
        }

        let version: Int
        let scenario: String
        let frontend: String
        let theme: String
        let size: String
        let cols: Int
        let rows: Int
        /// The text inset the transcript was laid out with; absent means 0.
        let textInset: Int?
        let window: Window?
        let prompt: PromptFit?
        let digest: String?
        let packets: [String]
    }

    enum Failure: Error, CustomStringConvertible {
        case unreadable(String, Error)
        case malformed(String)
        case rejected(String)
        case notPresented(String)
        case system(step: String, Error)
        case gridMismatch(scenario: String, size: String, expected: String, measured: String)
        case promptFitMismatch(scenario: String, size: String, expected: String, measured: String)
        case promptPaneWidthMismatch(scenario: String, size: String, expected: Int, measured: Int?)

        var description: String {
            switch self {
            case .unreadable(let path, let error): "cannot read \(path): \(error)"
            case .malformed(let message): message
            case .rejected(let message): message
            case .notPresented(let message): message
            case let .system(step, error):
                "\(step) failed: \(error) (\((error as NSError).domain) \((error as NSError).code))"
            case let .gridMismatch(scenario, size, expected, measured):
                "\(scenario) at \(size) pt: the transcript was laid out in \(expected), but this window reports \(measured). Update test/storyboard/macos_geometry.json."
            case let .promptFitMismatch(scenario, size, expected, measured):
                "\(scenario) at \(size) pt: the transcript laid the composer out in \(expected), but this window reports \(measured). Update the chrome's `prompt` in test/storyboard/macos_geometry.json."
            case let .promptPaneWidthMismatch(scenario, size, expected, measured):
                "\(scenario) at \(size) pt: the transcript requires a \(expected)-column prompt pane, but Metal presented \(measured.map { "\($0) columns" } ?? "no prompt pane"). Check the BEAM prompt fit relay."
            }
        }
    }

    /// Runs every job in `PREVIEW_STORYBOARD_JOBS` and returns the failures. Each job gets a fresh window and state.
    static func runAll() async -> [String] {
        guard let path = ProcessInfo.processInfo.environment["PREVIEW_STORYBOARD_JOBS"] else {
            return ["PREVIEW_STORYBOARD_JOBS is not set"]
        }
        let jobs: [Job]
        do {
            jobs = try JSONDecoder().decode([Job].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            return ["cannot read the job list \(path): \(error)"]
        }
        var failures: [String] = []
        for job in jobs {
            do {
                try await capture(job)
                print(job.output + ".png")
            } catch {
                failures.append("\(job.transcript): \(error)")
            }
        }
        return failures
    }

    private static func capture(_ job: Job) async throws {
        let transcript: Transcript
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            transcript = try decoder.decode(Transcript.self, from: Data(contentsOf: URL(fileURLWithPath: job.transcript)))
        } catch {
            throw Failure.unreadable(job.transcript, error)
        }
        guard transcript.version == 1, transcript.frontend == "macos", let size = transcript.window else {
            throw Failure.malformed("\(job.transcript) is not a macOS storyboard transcript")
        }

        let recorder = AnatomyPartRecorder()

        let appState = AppState()
        appState.windowTitle = "Minga"
        let encoder = PreviewFixtures.encoder()
        appState.encoder = encoder
        appState.gui.settingsState.sendAction = FrontendActionComposition.settingsStateHandler(encoder: encoder)

        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let fontManager = FontManager(name: "Menlo", size: 13, scale: scale)
        guard let renderer = CoreTextMetalRenderer() else {
            throw Failure.rejected("the production Metal renderer is unavailable")
        }
        renderer.setupRenderers(fontManager: fontManager)
        renderer.assetThumbnailCache = appState.gui.assetThumbnailCache

        let rect = NSRect(x: 0, y: 0, width: size.width, height: size.height)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let tooltip = transcript.scenario == "chrome.tooltip"
        let window = tooltip
            ? TooltipWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
            : NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        appState.nativeTitleBar = NativeTitleBarGeometry(window: window) ?? .standard
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = !tooltip
        window.acceptsMouseMovedEvents = tooltip

        var editor: EditorNSView?
        var pendingPreview: (windowID: UInt16, objectID: UInt32)?
        // The recorded packets replay through the same core the app uses, so the core commits, and produces the effects of, every frame.
        let framer = RecordedPacketFramer()
        let core = SettlementRecordingAuthority(EditorCoreSession())
        let dispatcher = CommandDispatcher(
            cols: UInt16(transcript.cols), rows: UInt16(transcript.rows), guiState: appState.gui,
            frameAuthority: core,
            applicationEffectSink: { effect in
                if case .inlineObjectPreview(let windowID, let objectID) = effect {
                    pendingPreview = (windowID, objectID)
                }
                apply(effect, appState: appState, window: window, editor: editor, renderer: renderer, fontManager: fontManager, scale: scale)
            }
        )
        dispatcher.fontManager = fontManager
        let view = EditorNSView(
            encoder: encoder, dispatcher: dispatcher, coreTextRenderer: renderer,
            fontManager: fontManager, reduceMotionEnabled: true)
        view.setCursorBlinkEnabled(false)
        view.editorInput = appState.gui.editorInput
        view.statusBarState = appState.gui.statusBarState
        editor = view
        appState.editorNSView = view
        appState.gui.assetThumbnailCache.onThumbnailReady = { [weak view] in
            view?.needsDisplay = true
        }
        // Tear the SwiftUI tree down and break the effect sink's cycle before releasing the editor.
        defer {
            view.dismissInlineObjectPreview()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            editor = nil
            appState.editorNSView = nil
        }

        // A recorded transcript is a run the BEAM drove to completion, so every frame in it must settle as applied, the last one included. A frame the
        // core refused, dropped or never finished would otherwise leave an earlier snapshot on screen to be captured as this scenario.
        for (index, encoded) in transcript.packets.enumerated() {
            guard let packet = Data(base64Encoded: encoded) else {
                throw Failure.malformed("\(transcript.scenario): packet \(index) is not base64")
            }
            let settledBefore = core.settlements.count
            dispatcher.dispatch(framer.packet(packet))
            // Every settlement the core made, whatever its status (a failed transaction and a dropped frame included), not only the statuses the dispatcher reports.
            if let refusal = core.settlements.dropFirst(settledBefore).first(where: { $0.status != .applied }) {
                throw Failure.rejected("\(transcript.scenario): packet \(index) was not applied: \(refusal.status) for frame \(refusal.generation)/\(refusal.frameSeq)")
            }
        }
        // A frame that began but never reached its commit_frame never settled, so the last frame that began is the last one the core settled only when none is left open.
        if let open = framer.openTransaction {
            throw Failure.rejected("\(transcript.scenario): the last frame (\(open.generation)/\(open.frameSeq)) never reached its commit_frame")
        }
        guard let finalFrame = core.settlements.last else {
            throw Failure.rejected("\(transcript.scenario): the transcript holds no frame")
        }
        guard dispatcher.lastCommittedGeneration == finalFrame.generation,
              dispatcher.lastCommittedFrameSeq == finalFrame.frameSeq else {
            throw Failure.rejected(
                "\(transcript.scenario): the last frame (\(finalFrame.generation)/\(finalFrame.frameSeq)) was not the one committed "
                    + "(\(dispatcher.lastCommittedGeneration)/\(dispatcher.lastCommittedFrameSeq))")
        }
        guard dispatcher.committedEditorSnapshot != nil else {
            throw Failure.rejected("\(transcript.scenario): no editor frame was committed")
        }
        appState.startup = nil

        let openWorkingFolderPopover = transcript.scenario.hasPrefix("minga.conversation.working_folder")
        let storyboardOpenPopover: String? = if openWorkingFolderPopover {
            "working_folder"
        } else if transcript.scenario.hasPrefix("windows.mcp_") {
            "mcp_status"
        } else {
            nil
        }
        let host = NSHostingView(rootView:
            PreviewRegistry.productionContentView(appState)
                .frame(width: CGFloat(size.width), height: CGFloat(size.height))
                .environment(\.anatomyPartRecorder, recorder)
                .environment(\.storyboardWorkingFolderPopoverOpen, openWorkingFolderPopover)
                .environment(\.storyboardOpenPopover, storyboardOpenPopover)
                .environment(\.motionPaused, true)
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                })
        window.contentView = host
        window.setContentSize(NSSize(width: size.width, height: size.height))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        if tooltip {
            try await presentTooltipWindow(window)
        } else {
            window.orderFrontRegardless()
        }

        let presented = try await waitForPresentation(
            of: dispatcher, view: view, host: host, scenario: transcript.scenario,
            requiresPrompt: transcript.prompt != nil
        )

        let measured = view.reportedGrid
        let expectedInset = transcript.textInset ?? 0
        guard Int(measured.cols) == transcript.cols, Int(measured.rows) == transcript.rows,
              Int(measured.textInset) == expectedInset else {
            throw Failure.gridMismatch(
                scenario: transcript.scenario, size: transcript.size,
                expected: "\(transcript.cols)x\(transcript.rows) inset \(expectedInset)",
                measured: "\(measured.cols)x\(measured.rows) inset \(measured.textInset)")
        }

        // The width must match the aperture exactly. The frontend may have room for more rows
        // than the BEAM's composer uses, but it must have room for every row in the transcript's fit.
        let measuredPrompt = view.reportedPromptFit
        switch (transcript.prompt, measuredPrompt) {
        case (nil, nil):
            break
        case let (expected?, actual?) where expected.cols == Int(actual.cols) && expected.rows <= Int(actual.rows):
            break
        default:
            throw Failure.promptFitMismatch(
                scenario: transcript.scenario, size: transcript.size,
                expected: transcript.prompt.map { "\($0.cols)x\($0.rows)" } ?? "no composer",
                measured: measuredPrompt.map { "\($0.cols)x\($0.rows)" } ?? "no composer")
        }
        if let expected = transcript.prompt {
            let columns = presented.snapshot.surface(for: 65534).map { Int($0.paneGeometry.textRect.width) }
            guard columns == expected.cols else {
                throw Failure.promptPaneWidthMismatch(
                    scenario: transcript.scenario, size: transcript.size, expected: expected.cols, measured: columns)
            }
        }

        if appState.gui.assetThumbnailCache.hasPendingDecodes {
            let decodeClock = ContinuousClock()
            let decodeDeadline = decodeClock.now.advanced(by: .seconds(5))
            while appState.gui.assetThumbnailCache.hasPendingDecodes && decodeClock.now < decodeDeadline {
                try await decodeClock.sleep(for: .milliseconds(20))
            }
            view.needsDisplay = true
            host.layoutSubtreeIfNeeded()
            host.display()
        }

        if let drag = storyboardDrag(transcript.scenario) {
            guard view.showStoryboardDrag(drag.files, overComposer: drag.overComposer) else {
                throw Failure.notPresented("\(transcript.scenario): the conversation is not on screen to drag over")
            }
        }

        switch transcript.scenario {
        case "minga.composer.attach_files":
            appState.gui.agentChatState.setDraftAttachmentItems([
                AgentDraftAttachmentItem(rowID: 1, kind: .file, label: "notes.txt", byteSize: 420),
                AgentDraftAttachmentItem(rowID: 2, kind: .selection, label: "lib/minga_editor/agent/image_attach.ex:197-240", byteSize: 1850),
            ])
        case "minga.composer.image.preview.hover":
            guard view.showStoryboardInlineObjectPreview(focused: false) else {
                throw Failure.notPresented("\(transcript.scenario): no inline object on screen to preview")
            }
        case "minga.composer.image.preview.keyboard":
            guard view.showStoryboardInlineObjectPreview(focused: true) else {
                throw Failure.notPresented("\(transcript.scenario): no inline object on screen to preview")
            }
        default:
            if let preview = pendingPreview {
                view.showInlineObjectPreview(windowID: preview.windowID, objectID: preview.objectID, focused: true)
            }
        }

        let (png, nativeTooltip): (Data, NativeTooltip?) = if tooltip {
            try await captureNativeTooltip(window: window, host: host, parts: recorder.frames)
        } else if view.inlineObjectPreviewPopoverWindow != nil || transcript.scenario.hasPrefix("minga.composer.image.preview.") {
            (try await captureWithInlineObjectPopover(window: window, host: host, view: view, scenario: transcript.scenario), nil)
        } else if storyboardOpenPopover != nil {
            (try await captureWithAttachedPopover(window: window, host: host, scenario: transcript.scenario, label: storyboardOpenPopover ?? "popover"), nil)
        } else {
            (try await settledPNG(window: window, host: host), nil)
        }
        let export = exportJSON(transcript: transcript, window: window, host: host, parts: recorder.frames,
                                folds: foldSummaryFrames(presented.geometry?.foldSummaries ?? [], view: view, window: window),
                                pixels: StoryboardPixels(png: png, scale: window.backingScaleFactor),
                                scale: window.backingScaleFactor, fontManager: fontManager,
                                snapshot: presented.snapshot, nativeTooltip: nativeTooltip)
        let base = URL(fileURLWithPath: job.output)
        try FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (nativeTooltip?.png ?? png).write(to: base.appendingPathExtension("png"), options: .atomic)
        try export.write(to: base.appendingPathExtension("json"), options: .atomic)
    }

    /// Captures the main editor window and composites the open inline-object preview popover window above it.
    private static func captureWithInlineObjectPopover(window: NSWindow, host: NSView, view: EditorNSView, scenario: String) async throws -> Data {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        var popWindow: NSWindow?
        while clock.now < deadline {
            if let candidate = view.inlineObjectPreviewPopoverWindow,
               candidate.frame.width > 1, candidate.frame.height > 1 {
                popWindow = candidate
                break
            }
            try await clock.sleep(for: .milliseconds(25))
        }
        guard let popWindow else {
            throw Failure.notPresented("\(scenario): inline-object preview popover window did not appear")
        }
        popWindow.contentView?.layoutSubtreeIfNeeded()
        popWindow.contentView?.display()

        // ScreenCaptureKit captures attached NSPopover child windows as part of the parent window's frame.
        return try await settledPNG(window: window, host: host)
    }

    /// Waits for a SwiftUI `.popover` child window attached to `window`, lays it out, and captures the composite window.
    private static func captureWithAttachedPopover(window: NSWindow, host: NSView, scenario: String, label: String) async throws -> Data {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        var popWindow: NSWindow?
        while clock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if let candidate = (window.childWindows ?? []).first(where: {
                NSStringFromClass(type(of: $0)).contains("Popover")
                    && $0.frame.width > 1
                    && $0.frame.height > 1
            }) {
                popWindow = candidate
                break
            }
            try await clock.sleep(for: .milliseconds(25))
        }
        guard let popWindow else {
            throw Failure.notPresented("\(scenario): attached \(label) popover window did not appear")
        }
        popWindow.contentView?.layoutSubtreeIfNeeded()
        popWindow.contentView?.display()

        // ScreenCaptureKit captures attached NSPopover child windows as part of the parent window's frame.
        return try await settledPNG(window: window, host: host)
    }

    /// The file drags the macOS-only drag scenarios show (#5297). A drag is frontend-local, so the BEAM transcript is the
    /// draft beneath it and the harness adds the drag through the editor view's own drop hit test.
    private static func storyboardDrag(_ scenario: String) -> (files: [DroppedFileCandidate], overComposer: Bool)? {
        func file(_ name: String) -> DroppedFileCandidate { DroppedFileCandidate(url: URL(fileURLWithPath: "/tmp/\(name)")) }
        switch scenario {
        case "minga.composer.image.drag.transcript": return ([file("shot.png")], false)
        case "minga.composer.image.drag.composer": return ([file("shot.png"), file("diagram.png")], true)
        case "minga.composer.image.drag.refused": return ([file("notes.bmp")], false)
        case "minga.composer.image.drag.mixed": return ([file("shot.png"), file("diagram.png"), file("notes.bmp")], false)
        default: return nil
        }
    }

    private static func presentTooltipWindow(_ window: NSWindow) async throws {
        guard let path = ProcessInfo.processInfo.environment["PREVIEW_TOOLTIP_READY"],
              let screen = NSScreen.screens.first, screen.frame.origin == .zero else {
            throw Failure.rejected("native tooltip capture needs the interactive PreviewHost launcher and a primary display")
        }
        window.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 20, y: screen.visibleFrame.minY + 80))
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        let ready = URL(fileURLWithPath: path)
        if !FileManager.default.fileExists(atPath: path) {
            try Data(String(ProcessInfo.processInfo.processIdentifier).utf8).write(to: ready, options: .atomic)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(8))
        while !(NSApp.isActive && window.isKeyWindow) && clock.now < deadline {
            try await clock.sleep(for: .milliseconds(25))
        }
        guard NSApp.isActive && window.isKeyWindow else {
            throw Failure.notPresented("the original PreviewHost did not become active with a key window")
        }
        guard CGPreflightPostEventAccess() else {
            throw Failure.rejected("PreviewHost is not permitted to post mouse events")
        }
    }

    private static func captureNativeTooltip(window: NSWindow, host: NSView, parts: [AnatomyPartFrame]) async throws -> (Data, NativeTooltip?) {
        guard let screen = window.screen, screen.frame.origin == .zero,
              let segment = parts.first(where: { $0.name == "modeline.segment" && $0.text == "needs_you: Needs you" }),
              let source = CGEventSource(stateID: .hidSystemState) else {
            throw Failure.notPresented("native tooltip has no needs-you anchor or HID source on the primary display")
        }
        let y = host.isFlipped ? segment.frame.midY : host.bounds.maxY - segment.frame.midY
        let anchor = host.convert(CGPoint(x: segment.frame.midX, y: y), to: nil)
        let visible = screen.visibleFrame
        let departureDistance: CGFloat = 64
        var target = window.convertPoint(toScreen: anchor)
        if !visible.contains(target) || !visible.contains(CGPoint(x: target.x, y: target.y + departureDistance)) {
            // Move the window, not its aperture. Hosted displays can be smaller than either canonical frame.
            let center = CGPoint(x: visible.midX, y: visible.midY - departureDistance / 2)
            window.setFrameOrigin(CGPoint(x: window.frame.minX + center.x - target.x,
                                          y: window.frame.minY + center.y - target.y))
            target = window.convertPoint(toScreen: anchor)
        }
        let away = CGPoint(x: target.x, y: target.y + departureDistance)
        let editorID = CGWindowID(window.windowNumber)
        guard visible.contains(target), visible.contains(away) else {
            throw Failure.notPresented("native tooltip anchor or departure point is offscreen: window=\(window.frame) visible=\(visible) target=\(target) away=\(away)")
        }

        func quartz(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x, y: screen.frame.maxY - point.y) }
        func move(_ point: CGPoint) {
            let location = quartz(point)
            let previous = CGEvent(source: nil)?.location ?? location
            guard let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                      mouseCursorPosition: location, mouseButton: .left) else { return }
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(location.x - previous.x))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(location.y - previous.y))
            event.post(tap: .cghidEventTap)
        }

        var received: CGPoint?
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
            if event.windowNumber == window.windowNumber {
                received = window.convertPoint(toScreen: event.locationInWindow)
            }
            return event
        }
        let original = NSEvent.mouseLocation
        let lostFocus = OSAllocatedUnfairLock(initialState: false)
        let notifications = NotificationCenter.default
        let inactive = notifications.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: nil) { _ in
            lostFocus.withLock { $0 = true }
        }
        let resigned = notifications.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: nil) { _ in
            lostFocus.withLock { $0 = true }
        }
        defer {
            if let monitor { NSEvent.removeMonitor(monitor) }
            notifications.removeObserver(inactive)
            notifications.removeObserver(resigned)
            move(original)
        }

        func requireFocus() throws {
            guard NSApp.isActive, window.isKeyWindow, !lostFocus.withLock({ $0 }) else {
                throw Failure.notPresented("PreviewHost lost focus during tooltip capture")
            }
        }
        func requirePointer(_ point: CGPoint) throws {
            let actual = NSEvent.mouseLocation
            guard hypot(actual.x - point.x, actual.y - point.y) < 2 else {
                throw Failure.notPresented("the pointer is not at the expected position \(point)")
            }
            try requireFocus()
        }
        func verifyMotion(_ point: CGPoint) async throws {
            received = nil
            move(point)
            try await Task.sleep(for: .milliseconds(200))
            guard let delivered = received, hypot(delivered.x - point.x, delivered.y - point.y) < 2 else {
                throw Failure.notPresented("PreviewHost did not receive mouse motion at \(point)")
            }
            try requirePointer(point)
        }
        func depart() async throws {
            // Cross the tracking edge. A single jump can leave AppKit help visible.
            for step in 1..<8 {
                try requireFocus()
                move(CGPoint(x: target.x, y: target.y + (away.y - target.y) * CGFloat(step) / 8))
                try await Task.sleep(for: .milliseconds(25))
            }
            try await verifyMotion(away)
        }
        func onScreen() throws -> [CGWindowID: ScreenWindow] {
            guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
                throw Failure.notPresented("cannot observe whether the native tooltip is on-screen")
            }
            let owner = ProcessInfo.processInfo.processIdentifier
            var own: [CGWindowID: ScreenWindow] = [:]
            for entry in windows where entry[kCGWindowOwnerPID as String] as? pid_t == owner {
                if let id = entry[kCGWindowNumber as String] as? CGWindowID {
                    own[id] = ScreenWindow(alpha: entry[kCGWindowAlpha as String] as? Double)
                }
            }
            guard let alpha = own[editorID]?.alpha, alpha > 0 else {
                throw Failure.notPresented("the native tooltip capture window is not visibly on-screen")
            }
            return own
        }
        func nearbyHelp(_ bounds: CGRect) -> Bool {
            bounds.width > 1 && bounds.height > 1 && bounds.width <= 400 && bounds.height <= 100
                && bounds.insetBy(dx: -100, dy: -100).contains(quartz(target))
        }

        try await depart()
        let clock = ContinuousClock()
        // The cursor may have started on this segment. Do not admit an already-visible panel as the dwell frame.
        let restingDeadline = clock.now.advanced(by: .seconds(4))
        while true {
            try requirePointer(away)
            let visible = try onScreen()
            let own = try await shareablePopups(excluding: editorID)
            if !own.contains(where: { candidate in
                guard nearbyHelp(candidate.frame), let presentation = visible[candidate.windowID] else { return false }
                return presentation.alpha != 0
            }) { break }
            guard clock.now < restingDeadline else {
                throw Failure.notPresented("a native help window remained visible in the resting frame")
            }
            try await clock.sleep(for: .milliseconds(150))
        }
        let resting = try await settledPNG(window: window, host: host)
        try requirePointer(away)
        try await verifyMotion(target)
        let scale = window.backingScaleFactor
        var observedText: Set<String> = []
        for _ in 0..<24 {
            try requirePointer(target)
            let own = try await shareablePopups(excluding: editorID)
            let visible = try onScreen()
            for popup in own where (visible[popup.windowID]?.alpha ?? 0) > 0 {
                let bounds = popup.frame
                guard nearbyHelp(bounds) else { continue }
                let image = try await captureWindow(windowID: popup.windowID, width: Int(bounds.width * scale),
                                                    height: Int(bounds.height * scale))
                let request = VNRecognizeTextRequest()
                do {
                    try VNImageRequestHandler(cgImage: image).perform([request])
                } catch {
                    throw Failure.system(step: "Vision text recognition of the native tooltip", error)
                }
                let words = request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ") ?? ""
                let text = words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                observedText.insert(text)
                // Vision sometimes reads the native middle dot as a hyphen. Require the entire hint either way.
                guard text == NativeTooltip.text || text == "1 agent needs you - SPC a l",
                      let alpha = try onScreen()[popup.windowID]?.alpha, alpha > 0 else { continue }
                try requirePointer(target)
                try await depart()
                let deadline = clock.now.advanced(by: .seconds(4))
                while clock.now < deadline {
                    try requirePointer(away)
                    let presentation = try onScreen()[popup.windowID]
                    if presentation == nil || presentation?.alpha == 0 {
                        let origin = quartz(CGPoint(x: window.frame.minX, y: window.frame.maxY))
                        let frame = bounds.offsetBy(dx: -origin.x, dy: -origin.y)
                        let tooltip = try compositeTooltip(editor: resting, tooltip: image, frame: frame, scale: scale)
                        return (resting, tooltip)
                    }
                    try await clock.sleep(for: .milliseconds(150))
                }
                throw Failure.notPresented("the native tooltip remained visible after moving away")
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw Failure.notPresented("dwell did not display the owned needs-you tooltip and its exact shortcut; OCR: \(observedText.sorted())")
    }

    private static func compositeTooltip(editor: Data, tooltip: CGImage, frame: CGRect, scale: CGFloat) throws -> NativeTooltip {
        guard let base = NSBitmapImageRep(data: editor)?.cgImage else {
            throw Failure.rejected("cannot decode the editor capture for the detached native tooltip")
        }
        let box = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: CGFloat(tooltip.width), height: CGFloat(tooltip.height))
        let window = CGRect(x: 0, y: 0, width: CGFloat(base.width), height: CGFloat(base.height))
        let canvas = window.union(box).integral
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(canvas.width), height: Int(canvas.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure.rejected("cannot compose the editor and its native tooltip")
        }
        func draw(_ image: CGImage, in box: CGRect) {
            context.draw(image, in: CGRect(x: box.minX - canvas.minX, y: canvas.maxY - box.maxY, width: box.width, height: box.height))
        }
        draw(base, in: window)
        draw(tooltip, in: box)
        guard let image = context.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw Failure.rejected("cannot encode the editor and its native tooltip")
        }
        return NativeTooltip(png: png, frame: frame)
    }

    /// The application effects a real app applies from the same packets; the rest have no visible effect in a still.
    private static func apply(_ effect: ApplicationCommitEffect, appState: AppState, window: NSWindow,
                              editor: EditorNSView?, renderer: CoreTextMetalRenderer, fontManager: FontManager, scale: CGFloat) {
        switch effect {
        case .fontChanged(let family, let size, let ligatures, let weight):
            let update = fontManager.setPrimaryFont(FontManager.Configuration(
                family: family, size: CGFloat(size), scale: scale, ligatures: ligatures, weight: weight))
            guard update.configurationChanged else { return }
            renderer.setupRenderers(fontManager: fontManager)
            editor?.fontConfigurationChanged(metricsChanged: update.metricsChanged)
        case .titleChanged(let title):
            appState.windowTitle = title
        case .windowBackgroundChanged(let red, let green, let blue):
            let r = CGFloat(red) / 255
            let g = CGFloat(green) / 255
            let b = CGFloat(blue) / 255
            let isDark = (r * 0.299 + g * 0.587 + b * 0.114) < 0.5
            appState.windowBgIsDark = isDark
            window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            // The continuously mounted editor clears to transparent outside the prompt pane.
            // Its backing window must use the theme, just as it does in the app.
            window.backgroundColor = NSColor(red: r, green: g, blue: b, alpha: 1)
        default:
            break
        }
    }

    /// Waits for the final frame and, for a conversation, for Metal to draw in the current composer aperture.
    private static func waitForPresentation(of dispatcher: CommandDispatcher, view: EditorNSView,
                                            host: NSView, scenario: String,
                                            requiresPrompt: Bool) async throws -> VisibleEditorPresentation {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while clock.now < deadline {
            host.layoutSubtreeIfNeeded()
            host.display()
            if let visible = dispatcher.visibleEditorPresentation, let committed = dispatcher.committedEditorSnapshot,
               visible.snapshot.generation == committed.generation, visible.snapshot.frameSeq == committed.frameSeq {
                let clip = visible.textLayout?.promptTransform?.clip
                if !requiresPrompt || (clip != nil && clip == view.agentPromptPlacement?.rect) {
                    return visible
                }
            }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(16))))
        }
        let requirement = requiresPrompt ? " in the current composer aperture" : ""
        throw Failure.notPresented("\(scenario): the editor did not present frame \(dispatcher.committedEditorSnapshot?.frameSeq ?? 0)\(requirement) within 10 s")
    }

    /// Requires three identical compositor frames, so a capture never catches a half-laid-out window.
    private static func settledPNG(window: NSWindow, host: NSView) async throws -> Data {
        let scale = window.backingScaleFactor
        let width = Int(window.frame.width * scale)
        let height = Int(window.frame.height * scale)
        var previous: Data?
        var identical = 0
        for _ in 0..<30 {
            host.layoutSubtreeIfNeeded()
            host.display()
            let image = try await captureWindow(
                windowID: CGWindowID(window.windowNumber), width: width, height: height)
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw Failure.rejected("PNG encoding failed")
            }
            identical = png == previous ? identical + 1 : 1
            if identical == 3 { return png }
            previous = png
            try await Task.sleep(for: .milliseconds(80))
        }
        throw Failure.notPresented("the window did not settle to three identical frames")
    }

    private nonisolated static func shareablePopups(excluding editorID: CGWindowID) async throws -> [(windowID: CGWindowID, frame: CGRect)] {
        let content = try await shareableContent()
        return content.windows.compactMap { window in
            window.windowID == editorID ? nil : (window.windowID, window.frame)
        }
    }

    /// The window as the compositor draws it, Metal editor included. PreviewHost's own capture transport stays private
    /// to its delegate, so the chrome preview evidence can share it between revisions unchanged.
    private nonisolated static func captureWindow(windowID: CGWindowID, width: Int, height: Int) async throws -> CGImage {
        let content = try await shareableContent()
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw Failure.notPresented("the storyboard window is not shareable with ScreenCaptureKit")
        }
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        // Compare frames in a fixed color space, not the connected display's profile.
        configuration.colorSpaceName = CGColorSpace.sRGB
        do {
            return try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
        } catch {
            throw Failure.system(step: "ScreenCaptureKit capture of window \(windowID)", error)
        }
    }

    private nonisolated static func shareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.currentProcess
        } catch {
            throw Failure.system(step: "ScreenCaptureKit shareable content of PreviewHost", error)
        }
    }

    /// The surface and the inks under each Act menu part that shows text, so the audit can tell that the menu drew its
    /// words. Decision keys and row shortcuts are one ink; a label can hold an icon and words.
    private static func samples(_ parts: [AnatomyPartFrame], pixels: StoryboardPixels?) -> [[String: Any]] {
        guard let pixels else { return [] }
        return parts.compactMap { part in
            guard part.name.hasPrefix("actMenu."), let text = part.text,
                  !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            let isKeycap = part.name == "actMenu.key" || part.name == "actMenu.shortcut"
            guard let sample = pixels.sample(part.frame, singleInk: isKeycap) else { return nil }
            return ["part": part.name, "text": text, "inks": sample.inks, "bg": sample.bg]
        }
    }

    /// A closed fold's capsule, closer and count as the renderer drew them, in window points with a top-left origin. Metal
    /// draws them, so no view can tag them with `anatomyPart`; the renderer reports them with the frame's other geometry.
    /// Only a decoration fold has a count, so its capsule is marked for the audit.
    private struct FoldSummaryFrame {
        let capsule: CGRect
        let capsuleText: String
        let decoration: Bool
        let closer: CGRect?
        let closerText: String?
        let count: CGRect?
        let countText: String?
    }

    private static func windowFrame(_ rect: CGRect, view: NSView, window: NSWindow) -> CGRect {
        let base = view.convert(rect, to: nil)
        return CGRect(x: base.minX, y: window.frame.height - base.maxY, width: base.width, height: base.height)
    }

    private static func foldSummaryFrames(_ summaries: [PresentedEditorGeometry.FoldSummary], view: NSView,
                                          window: NSWindow) -> [FoldSummaryFrame] {
        summaries.map {
            FoldSummaryFrame(capsule: windowFrame($0.capsule, view: view, window: window),
                             capsuleText: $0.capsuleText, decoration: $0.decoration,
                             closer: $0.closer.map { windowFrame($0, view: view, window: window) }, closerText: $0.closerText,
                             count: $0.count.map { windowFrame($0, view: view, window: window) }, countText: $0.countText)
        }
    }

    /// The capsule's glyph on its fill and the count's words on the editor, each sampled as its own part so the audit can
    /// tell that both were drawn. The glyph is sampled in the capsule's middle cell, clear of the pill's rounded ends.
    private static func foldSamples(_ folds: [FoldSummaryFrame], pixels: StoryboardPixels?) -> [[String: Any]] {
        guard let pixels else { return [] }
        return folds.flatMap { fold -> [[String: Any]] in
            var samples: [[String: Any]] = []
            let glyph = fold.capsule.insetBy(dx: fold.capsule.width / 3, dy: 0)
            if let sample = pixels.sample(glyph, singleInk: true) {
                samples.append(["part": "editor.foldCapsule", "text": fold.capsuleText, "inks": sample.inks, "bg": sample.bg])
            }
            if let count = fold.count, let text = fold.countText, let sample = pixels.sample(count) {
                samples.append(["part": "editor.foldCount", "text": text, "inks": sample.inks, "bg": sample.bg])
            }
            return samples
        }
    }

    // Record visible authored marks independently of pixel antialiasing and transient unit IDs.
    private static func authorship(_ snapshot: CommittedEditorSnapshot) -> [[String: Any]] {
        snapshot.surfaces.flatMap { surface -> [[String: Any]] in
            guard let gutter = surface.gutter.gutter, let authored = surface.authorship, !authored.isEmpty else {
                return []
            }
            var firstSourceRow = true
            return surface.content.presentedRows(visibleRanks: surface.visibleRanks).rows.enumerated().compactMap { offset, row -> [String: Any]? in
                guard row.showsSourceText else { return nil }
                let pin = firstSourceRow
                firstSourceRow = false
                guard let mark = authored.mark(line: row.bufLine, pin: pin, continuation: row.rowType == GUIVisualRowType.wrapContinuation.rawValue) else {
                    return nil
                }
                return ["row": Int(gutter.contentRow) + offset, "column": gutter.contentCol,
                        "role": mark.role, "head": mark.isHead, "shared": mark.sharedWithUser]
            }
        }
    }

    /// The accessibility tree as a flat list in document order, frames in window points with a top-left origin, rounded to half a point.
    private static func exportJSON(transcript: Transcript, window: NSWindow, host: NSView, parts: [AnatomyPartFrame],
                                   folds: [FoldSummaryFrame], pixels: StoryboardPixels?, scale: CGFloat,
                                   fontManager: FontManager,
                                   snapshot: CommittedEditorSnapshot, nativeTooltip: NativeTooltip?) -> Data {
        let elements = AnatomyExport.elements(of: host, in: window)
        var measured = AnatomyExport.parts(parts)
        for fold in folds {
            let tail: [(String, CGRect?, String?)] = [("editor.foldCapsule", fold.capsule, fold.capsuleText),
                                                      ("editor.foldCloser", fold.closer, fold.closerText),
                                                      ("editor.foldCount", fold.count, fold.countText)]
            for case let (name, frame?, text?) in tail {
                var entry: [String: Any] = [
                    "part": name, "text": text,
                    "frame": [half(frame.minX), half(frame.minY), half(frame.width), half(frame.height)],
                ]
                if name == "editor.foldCapsule", fold.decoration { entry["fold"] = "decoration" }
                measured.append(entry)
            }
        }
        if let tooltip = nativeTooltip {
            let frame = tooltip.frame
            measured.append([
                "part": "modeline.tooltip", "text": NativeTooltip.text,
                "frame": [half(frame.minX), half(frame.minY), half(frame.width), half(frame.height)],
            ])
        }
        var object: [String: Any] = [
            "version": 1,
            "scenario": transcript.scenario,
            "frontend": "macos",
            "theme": transcript.theme,
            "size": transcript.size,
            "window": ["width": window.frame.width, "height": window.frame.height],
            "backing_scale": scale,
            "grid": ["cols": transcript.cols, "rows": transcript.rows],
            "transcript_digest": transcript.digest ?? "",
            "editor_font": [
                "postscript_name": CTFontCopyPostScriptName(fontManager.primary.ctFont) as String,
                "size": CTFontGetSize(fontManager.primary.ctFont),
            ],
            "parts": measured,
            "elements": elements,
            // Inks read from the pixels, so the layout audit can tell the Act menu and fold parts were drawn. Not part of
            // the baseline: antialiasing can move a sampled colour by a step between runners.
            "samples": samples(parts, pixels: pixels) + foldSamples(folds, pixels: pixels),
        ]
        let marks = authorship(snapshot)
        if !marks.isEmpty { object["authorship"] = marks }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    private static func half(_ value: CGFloat) -> Double { AnatomyExport.half(value) }
}

/// Passes every call to the Storyboard replay's core and records each frame it settles, whatever its status, so the replay can require that every frame of a recorded run was applied: `CommandDispatcher.onTransactionResult` reports neither a dropped frame nor anything it did not publish or reject.
@MainActor
private final class SettlementRecordingAuthority: FrameCommitAuthority {
    private let core: EditorCoreSession
    /// Every frame and failed transaction the core settled, in wire order.
    private(set) var settlements: [MingaFrameSettlement] = []

    init(_ core: EditorCoreSession) {
        self.core = core
    }

    var committedFrame: MingaFrameIdentity? { core.committedFrame }
    func receive(_ deliveries: MingaInboundDeliveries) { core.receive(deliveries) }
    func step() -> MingaSettleStep {
        let step = core.step()
        if case .settled(let settlement) = step { settlements.append(settlement) }
        return step
    }
    func acknowledge() { core.acknowledge() }
    func takeEffects() -> [MingaCoreEffect] { core.takeEffects() }
    func chromeSnapshot() -> MingaChromeSnapshot? { core.chromeSnapshot() }
    func conversationSnapshot() -> MingaConversationSnapshot? { core.conversationSnapshot() }
    func editorSnapshot() -> MingaEditorSnapshot? { core.editorSnapshot() }
    func replaceConnection() { core.replaceConnection() }
    func fork() -> MingaCoreFork? { core.fork() }
    func install(_ packet: MingaPreparedPacket, step: Int) -> Bool {
        guard core.install(packet, step: step) else { return false }
        if case .settled(let settlement) = packet.steps[step].step { settlements.append(settlement) }
        return true
    }
    func receive(_ packet: MingaPreparedPacket, from step: Int) { core.receive(packet, from: step) }
    func write(_ statuses: [Data]) { core.write(statuses) }
}
