#if MINGA_VISIBLE_RESPONSE
import AppKit
import Metal
import ScreenCaptureKit
import SwiftUI
import Synchronization

/// An attempt identifies a render, not a commit. A local scroll can draw the same commit many times.
enum VisibleTrace {
    enum Event: Encodable, Sendable {
        case scheduled(action: Int, target: Double)
        case input(action: Int, step: Int)
        case dispatched(action: Int, step: Int)
        case key(input: UInt32)
        case begin(generation: UInt32, frame: UInt32)
        case apply(generation: UInt32, frame: UInt32, input: UInt32, mode: String, drawer: Bool)
        case draw(generation: UInt32, frame: UInt32, attempt: UInt64, row: Int, col: Int, origin: Int, offset: Float)
        case atlas(attempt: UInt64, poolSlot: Int, occupied: Int, capacity: Int, text: Int, rows: Int,
                   uploads: Int, bytes: Int, evictions: Int)
        case submit(attempt: UInt64, copy: Bool)
        case gpu(attempt: UInt64, copy: Bool, start: Double, end: Double, completed: Bool)
        case present(attempt: UInt64, drawable: Int)
        case display(attempt: UInt64, drawable: Int, presented: Double)
        case refresh(timestamp: Double)
        case pixels(status: Int, time: Double, width: Int, height: Int, stride: Int, idle: Bool)
    }

    struct Stamp: Encodable {
        let t: Double
        let event: Event
    }

    static let stages = ProcessInfo.processInfo.environment["MINGA_RESPONSE_TRACE"] == "1"
    static let gutterRows = ProcessInfo.processInfo.environment["MINGA_GUTTER_ROWS"].flatMap(Int.init)
    static let continuous = gutterRows != nil && ProcessInfo.processInfo.environment["MINGA_GUTTER_CONTINUOUS"] == "1"
    static let events = Mutex<[Stamp]>([])

    static func record(_ event: Event, always: Bool = false) {
        record(event, at: CACurrentMediaTime(), always: always)
    }

    /// Records `event` as having happened at `t`, a `CACurrentMediaTime()` taken earlier.
    static func record(_ event: Event, at t: Double, always: Bool = false) {
        guard stages || always else { return }
        events.withLock { $0.append(Stamp(t: t, event: event)) }
    }

    @MainActor static func draw(_ snapshot: CommittedEditorSnapshot, attempt: UInt64, offset: Float) {
        guard stages, let content = snapshot.activeSurface?.content else { return }
        record(.draw(generation: snapshot.generation, frame: snapshot.frameSeq, attempt: attempt,
                     row: Int(content.cursorRow), col: Int(content.cursorCol), origin: content.presentationRowOrigin, offset: offset))
    }

    static func observe(_ buffer: MTLCommandBuffer, attempt: UInt64, copy: Bool) {
        guard stages else { return }
        buffer.addCompletedHandler { done in
            record(.gpu(attempt: attempt, copy: copy, start: done.gpuStartTime, end: done.gpuEndTime, completed: done.status == .completed))
        }
        record(.submit(attempt: attempt, copy: copy))
    }
}

/// Read only this process's editor window. Keep pixel work and file writes off the main thread.
private final class WindowSamples: NSObject, SCStreamOutput, Sendable {
    let file: FileHandle
    let queue = DispatchQueue(label: "minga.bench.window")
    let failure = Mutex<String?>(nil)
    private let strip = Mutex(Data())

    init(_ url: URL) throws {
        try Data().write(to: url)
        file = try FileHandle(forWritingTo: url)
    }

    func start(id: CGWindowID, width: Int, height: Int) async throws -> SCStream {
        let content = try await SCShareableContent.currentProcess
        guard let window = content.windows.first(where: { $0.windowID == id }) else { throw Failure("Editor window not shareable") }
        let config = SCStreamConfiguration()
        let density = VisibleTrace.continuous ? 2 : 1
        config.width = width * density
        config.height = height * density
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.colorSpaceName = CGColorSpace.sRGB
        config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        return stream
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let status = info?[.status] as? Int ?? -1
        let time = (info?[.displayTime] as? UInt64).map(Self.hostSeconds) ?? 0
        func record(width: Int = 0, height: Int = 0, stride: Int = 0) {
            let idle = time > 0 && status == SCFrameStatus.idle.rawValue
            VisibleTrace.record(.pixels(status: status, time: time, width: width, height: height, stride: stride, idle: idle), always: true)
        }
        guard status == SCFrameStatus.complete.rawValue, time > 0,
              let buffer = sample.imageBuffer, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            record()
            return
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            record()
            return
        }
        let height = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        do {
            if VisibleTrace.continuous {
                // Keep the left 160 points at native 2x. Do not write the rest
                // of a full Retina window sixty times per second.
                let width = min(CVPixelBufferGetWidth(buffer), 320)
                let bytes = width * 4
                record(width: width, height: height, stride: bytes)
                try strip.withLock { data in
                    if data.count != bytes * height { data.count = bytes * height }
                    data.withUnsafeMutableBytes { destination in
                        guard let start = destination.baseAddress else { return }
                        for row in 0..<height {
                            memcpy(start + row * bytes, base + row * stride, bytes)
                        }
                    }
                    try file.write(contentsOf: data)
                }
            } else {
                record(width: CVPixelBufferGetWidth(buffer), height: height, stride: stride)
                try file.write(contentsOf: Data(bytesNoCopy: base, count: stride * height, deallocator: .none))
            }
        } catch {
            failure.withLock { $0 = error.localizedDescription }
        }
    }

    static func hostSeconds(_ ticks: UInt64) -> Double {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(ticks) * Double(base.numer) / Double(base.denom) * 1e-9
    }
}

private struct Failure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// One finite, foreground replay, enabled only by the benchmark's build flag and launch environment.
@MainActor package final class VisibleResponse {
    package static func start(_ editor: EditorNSView) {
        guard let path = ProcessInfo.processInfo.environment["MINGA_RESPONSE_OUTPUT"] else { return }
        let output = URL(fileURLWithPath: path)
        Task {
            do {
                try await VisibleResponse().run(editor, output: output)
            } catch {
                try? String(describing: error).write(to: output.appending(path: "error.txt"), atomically: true, encoding: .utf8)
            }
            NSApp.terminate(nil)
        }
    }

    /// Resize by the difference in *presented* rows, preserving the chrome and sub-row remainder.
    private func fit(_ target: Int, in window: NSWindow, editor: EditorNSView) async throws {
        guard let pane = editor.dispatcher.visibleEditorPresentation?.snapshot.activeSurface else {
            throw Failure("No presented pane for row fit")
        }
        var frame = window.frame
        frame.size.height += CGFloat(target - Int(pane.paneGeometry.textRect.height)) * editor.effectiveCellHeight
        window.setFrame(frame, display: true)
        window.center()
        try await Task.sleep(for: .seconds(1))
        guard let resized = editor.dispatcher.visibleEditorPresentation?.snapshot.activeSurface,
              resized.paneGeometry.textRect.height == target, window.screen?.visibleFrame.contains(window.frame) == true else {
            throw Failure("Expected \(target) fully on-screen rows; got \(String(describing: editor.dispatcher.visibleEditorPresentation?.snapshot.activeSurface?.paneGeometry.textRect.height)) in \(window.frame)")
        }
    }

    /// A compositor-side change every refresh keeps the window stream sampling
    /// through a motionless editor. No editor invalidation or display-link work.
    private func beacon(in window: NSWindow, editor: EditorNSView) throws -> NSView {
        guard let parent = window.contentView?.superview, window.backingScaleFactor == 2 else {
            throw Failure("Continuous gutter sampling requires a 2x window")
        }
        guard let theme = editor.editorPresentationSnapshot?.themeColors else {
            throw Failure("Continuous gutter sampling requires the presented editor theme")
        }
        let view = NSView(frame: parent.convert(CGRect(x: 125, y: 7, width: 6, height: 6), from: nil))
        let backdrop = CALayer(), clock = CALayer()
        backdrop.backgroundColor = NSColor(theme.roleColor(.surfaceBar)).cgColor
        clock.frame = view.bounds
        clock.backgroundColor = NSColor(theme.roleColor(.text)).cgColor
        backdrop.addSublayer(clock)
        view.layer = backdrop
        view.wantsLayer = true
        parent.addSubview(view, positioned: .above, relativeTo: nil)
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = 0.4
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        clock.add(animation, forKey: "clock")
        return view
    }

    private var lostFocus = false
    private weak var window: NSWindow?

    @objc private func tick(_ link: CADisplayLink) {
        if !focused { lostFocus = true }
        VisibleTrace.record(.refresh(timestamp: link.timestamp), always: true)
    }

    private var focused: Bool {
        NSApp.isActive && window?.isKeyWindow == true && window?.occlusionState.contains(.visible) == true
    }

    private func run(_ editor: EditorNSView, output: URL) async throws {
        guard let window = editor.window else { throw Failure("No editor window") }
        self.window = window
        // Replayed events go straight to this window. A queued event instead came from
        // outside the replay: discard it before it reaches the editor or its capture.
        guard let monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel
        ], handler: { [weak self] _ in
            self?.lostFocus = true
            return nil
        }) else { throw Failure("Cannot guard the foreground replay") }
        defer { NSEvent.removeMonitor(monitor) }
        let plan = try Data(contentsOf: output.appending(path: "plan.json"))
        guard let actions = try JSONSerialization.jsonObject(with: plan) as? [[String: Any]] else { throw Failure("Invalid plan") }
        window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 960, height: 680)), display: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        try await Task.sleep(for: .seconds(1))
        if let rows = VisibleTrace.gutterRows { try await fit(rows, in: window, editor: editor) }
        guard focused, let pane = editor.dispatcher.visibleEditorPresentation?.snapshot.activeSurface else {
            throw Failure("The benchmark needs the foreground editor window and a presented pane")
        }
        let rect = pane.paneGeometry.textRect, cw = editor.cellWidth, rh = editor.effectiveCellHeight
        let inset = editor.dispatcher.drawsGutterMargins ? CoreTextMetalRenderer.gutterPixelPaddingPt : 0
        func point(_ row: Double, _ col: Double) -> CGPoint {
            editor.convert(CGPoint(x: inset + (Double(rect.col) + col) * cw, y: (Double(rect.row) + row) * rh), to: nil)
        }
        let origin = point(0, 0), size = window.frame.size
        let font = editor.fontManager.configuration
        let before = CACurrentMediaTime()
        let host = WindowSamples.hostSeconds(mach_absolute_time())
        let after = CACurrentMediaTime()
        // Exercise just the renderer's Reduce Motion input, never mutate a system preference.
        let renderer = editor.coreTextRenderer
        if actions.first?["cursorReduceMotion"] as? Bool == true {
            renderer.setCursorAnimationReduceMotionDisabled(true)
        }
        let details: [String: Any] = [
            "display": window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 ?? 0,
            "cursorPreference": renderer.cursorAnimateConfigEnabled,
            "cursorReduceMotion": renderer.cursorAnimationReduceMotionDisabled,
            "cursorAnimate": renderer.cursorAnimateEnabled, "cursorDuration": renderer.cursorAnimationDuration,
            "width": Int(size.width), "height": Int(size.height), "scale": window.backingScaleFactor,
            "font": font.family, "fontSize": font.size, "cell": [cw, rh], "origin": [origin.x, size.height - origin.y],
            "rows": Int(rect.height), "cols": Int(rect.width), "totalLines": Int(pane.paneGeometry.viewport.totalLines),
            "visualRows": Int(pane.paneGeometry.viewport.totalVisualRows), "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "reduceMotion": NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "foreground": focused,
            "hostMinusCASeconds": [host - after, host - before]
        ]
        try JSONSerialization.data(withJSONObject: details).write(to: output.appending(path: "window.json"))
        let link = window.displayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        // A coalesced sleep can shift a sparse first input by a millisecond. Use one strict timer for paired replays.
        let phaseTimer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        phaseTimer.activate()
        defer { phaseTimer.cancel() }
        func waitUntil(_ target: CFTimeInterval) async {
            let delay = target - CACurrentMediaTime()
            guard delay > 0 else { return }
            await withCheckedContinuation { continuation in
                phaseTimer.setEventHandler { continuation.resume() }
                phaseTimer.schedule(deadline: .now() + delay, leeway: .nanoseconds(0))
            }
        }
        let paired = actions.first?["phase"] != nil
        let clock = VisibleTrace.continuous || (paired && window.backingScaleFactor == 2) ? try beacon(in: window, editor: editor) : nil
        defer { clock?.removeFromSuperview() }
        let samples = try WindowSamples(output.appending(path: "window.bgra"))
        let pixels = ProcessInfo.processInfo.environment["MINGA_RESPONSE_PIXELS"] == "1"
        let stream = pixels ? try await samples.start(id: CGWindowID(window.windowNumber), width: Int(size.width), height: Int(size.height)) : nil
        try await Task.sleep(for: .milliseconds(300))
        for (index, action) in actions.enumerated() {
            // Pointer latency starts at the first movement, not the press or the zero-delta begin.
            var movementTarget: CFTimeInterval?
            if let phase = action["phase"] as? Double {
                let period = link.targetTimestamp - link.timestamp
                guard period > 0 else { throw Failure("No active display clock for paired input") }
                let lead = Double(action["intervalMs"] as? Int ?? 0) / 1000
                let target = link.targetTimestamp + (phase + ceil(lead / period)) * period
                VisibleTrace.record(.scheduled(action: index, target: target), always: true)
                if lead > 0 { movementTarget = target }
                await waitUntil(target - lead)
            }
            guard focused, !lostFocus, window.firstResponder === editor, window.frame.size == size else {
                throw Failure("Interrupted at action \(index): foreground=\(focused), prior focus loss=\(lostFocus), editor responder=\(window.firstResponder === editor), size=\(window.frame.size)")
            }
            let number = window.windowNumber
            let time = ProcessInfo.processInfo.systemUptime
            func send(_ event: NSEvent, step: Int) {
                VisibleTrace.record(.input(action: index, step: step), always: true)
                window.sendEvent(event)
                VisibleTrace.record(.dispatched(action: index, step: step), always: true)
            }
            switch try DriverCommand.parse(action) {
            case .key(let keys):
                for (step, key) in keys.enumerated() {
                    let events = DriverEvents.keyEvents(key, windowNumber: number, timestamp: time)
                    guard events.count == 2 else { throw Failure("Cannot construct key") }
                    send(events[0], step: step)
                    if let count = action["repeat"] as? Int {
                        let stroke = KeyStroke(key)
                        for i in 1...count {
                            try await Task.sleep(for: .milliseconds(24))
                            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: stroke.flags,
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number, context: nil,
                                characters: stroke.characters, charactersIgnoringModifiers: stroke.charactersIgnoringModifiers,
                                isARepeat: true, keyCode: stroke.keyCode) else { throw Failure("Cannot construct repeat") }
                            send(event, step: i)
                        }
                    }
                    window.sendEvent(events[1])
                }
            case .drag(let drag):
                guard case .cell(let row, let col) = drag.from, case .to(.cell(let endRow, let endCol)) = drag.end else { throw Failure("Drag must name cells") }
                // CoreText hits insertion boundaries. Stay on the leading side of each cell, not the midpoint tie.
                let path = DriverEvents.dragPath(from: point(Double(row) + 0.5, Double(col) + 0.2),
                    to: point(Double(endRow) + 0.5, Double(endCol) + 0.2), steps: drag.steps)
                guard let events = DriverEvents.dragEvents(drag, locations: path, windowNumber: number, timestamp: time) else { throw Failure("Cannot construct drag") }
                for (i, event) in events.enumerated() {
                    if i == 1, let movementTarget { await waitUntil(movementTarget) }
                    else if i > 0 { try await Task.sleep(for: .milliseconds(drag.intervalMilliseconds)) }
                    send(event, step: i)
                }
            case .scroll(let gesture):
                for (i, wheel) in DriverEvents.gesture(gesture, rowHeight: rh).enumerated() {
                    if i == 1, let movementTarget { await waitUntil(movementTarget) }
                    else if i > 0 { try await Task.sleep(for: .milliseconds(gesture.intervalMilliseconds)) }
                    guard let event = DriverEvents.wheelEvent(wheel, location: point(5, 10), windowNumber: number,
                                                             timestamp: ProcessInfo.processInfo.systemUptime) else { throw Failure("Cannot construct wheel") }
                    send(event, step: i)
                }
            default: throw Failure("Unsupported benchmark action")
            }
            try await Task.sleep(for: .milliseconds(action["pause"] as? Int ?? 180))
        }
        try await stream?.stopCapture()
        samples.queue.sync {}
        try samples.file.close()
        if let error = samples.failure.withLock({ $0 }) { throw Failure(error) }
        guard !lostFocus, focused else { throw Failure("Foreground lost during capture") }
        try JSONEncoder().encode(VisibleTrace.events.withLock { $0 }).write(to: output.appending(path: "events.json"), options: .atomic)
    }
}
#endif
