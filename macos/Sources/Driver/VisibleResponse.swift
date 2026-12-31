#if MINGA_VISIBLE_RESPONSE
import AppKit
import Darwin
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

/// Fixed-budget FIFO that decouples ScreenCaptureKit callbacks from stream or raw file I/O.
/// Owns copied pixel bytes before CVPixelBuffer unlock and invalidates on overflow instead of stalling.
private final class PixelHandoff: @unchecked Sendable {
    // @unchecked: all mutable state is guarded by `condition`, which must wait (Mutex cannot).
    enum Sink {
        case socket(Int32)
        case rawFile(Int32)
    }

    struct Stats: Encodable {
        let mode: String
        let rawRecording: Bool
        let continuous: Bool
        let bufferBudgetBytes: Int
        let peakBufferedBytes: Int
        let acceptedSamples: Int
        let acceptedImages: Int
        let bytesStreamed: UInt64
        let rawBytesWritten: UInt64
        let processLogicalWritesDelta: UInt64
        let processDiskIoBytesWrittenDelta: UInt64
        let overflowSample: Int?
    }

    private struct Item {
        let header: [UInt8]
        let payload: Data?
        let byteCount: Int
    }

    static let defaultBudgetBytes = 64 * 1024 * 1024

    private let sink: Sink
    private let fd: Int32
    private let budgetBytes: Int
    private let continuous: Bool
    private let condition = NSCondition()
    private var queue: [Item?] = []
    private var head = 0
    private var freePool: [Data] = []
    private var freePoolBytes = 0
    private var bufferedBytes = 0
    private var peakBufferedBytes = 0
    private var acceptedSamples = 0
    private var acceptedImages = 0
    private var bytesStreamed: UInt64 = 0
    private var rawBytesWritten: UInt64 = 0
    private var overflowSample: Int?
    private var failureMessage: String?
    private var closing = false
    private var finished = false
    private var closedDescriptor = false
    private let startWrites: (logical: UInt64, disk: UInt64)

    init(sink: Sink, budgetBytes: Int, continuous: Bool) {
        self.sink = sink
        switch sink {
        case .socket(let descriptor), .rawFile(let descriptor):
            self.fd = descriptor
        }
        self.budgetBytes = budgetBytes
        self.continuous = continuous
        self.startWrites = Self.writeCounters()
        let thread = Thread { [self] in
            self.drainLoop()
        }
        thread.name = "minga.bench.pixel-writer"
        thread.start()
    }

    var currentFailure: String? {
        condition.lock()
        defer { condition.unlock() }
        return failureMessage
    }

    /// Reserves space in the bounded budget and returns a reusable owned buffer before unlocking pixels.
    func acquireSlot(byteCount: Int, sampleIndex: Int) -> Data? {
        condition.lock()
        defer { condition.unlock() }
        guard failureMessage == nil, !closing else { return nil }
        guard bufferedBytes + byteCount <= budgetBytes else {
            overflowSample = sampleIndex
            failLocked("Pixel buffer overflow at sample \(sampleIndex): buffered \(bufferedBytes) + \(byteCount) exceeds budget \(budgetBytes) bytes")
            return nil
        }
        bufferedBytes += byteCount
        if bufferedBytes > peakBufferedBytes { peakBufferedBytes = bufferedBytes }
        if let index = freePool.lastIndex(where: { $0.count == byteCount }) {
            let slot = freePool.remove(at: index)
            freePoolBytes -= byteCount
            return slot
        }
        while !freePool.isEmpty && bufferedBytes + freePoolBytes > budgetBytes {
            let evicted = freePool.removeLast()
            freePoolBytes -= evicted.count
        }
        return Data(count: byteCount)
    }

    func enqueueSample(header: [UInt8], payload: Data?, byteCount: Int) {
        condition.lock()
        defer { condition.unlock() }
        if failureMessage != nil || closing {
            if byteCount > 0 { bufferedBytes = max(0, bufferedBytes - byteCount) }
            return
        }
        queue.append(Item(header: header, payload: payload, byteCount: byteCount))
        acceptedSamples += 1
        if byteCount > 0 { acceptedImages += 1 }
        condition.signal()
    }

    /// Captures the dispatch timestamp inside the queue lock so no later sample can precede this marker.
    func enqueueInput(action: Int, step: Int) -> Double {
        condition.lock()
        defer { condition.unlock() }
        let time = CACurrentMediaTime()
        if case .socket = sink, failureMessage == nil, !closing {
            let header = Self.packHeader(kind: 1, a: action, b: step, c: 0, d: 0, flags: 0,
                                         payloadBytes: 0, sampleIndex: 0, time: time, callbackTime: 0)
            queue.append(Item(header: header, payload: nil, byteCount: 0))
            condition.signal()
        }
        return time
    }

    func enqueueRefresh(timestamp: Double) {
        guard case .socket = sink else { return }
        let header = Self.packHeader(kind: 2, a: 0, b: 0, c: 0, d: 0, flags: 0,
                                     payloadBytes: 0, sampleIndex: 0, time: timestamp, callbackTime: 0)
        condition.lock()
        defer { condition.unlock() }
        guard failureMessage == nil, !closing else { return }
        queue.append(Item(header: header, payload: nil, byteCount: 0))
        condition.signal()
    }

    func recordFailure(_ message: String) {
        condition.lock()
        defer { condition.unlock() }
        failLocked(message)
    }

    /// Waits for all accepted samples to reach the consumer and closes the sink.
    func finish() -> Stats {
        condition.lock()
        closing = true
        condition.broadcast()
        while !finished {
            condition.wait()
        }
        let endWrites = Self.writeCounters()
        let stats = Stats(
            mode: { if case .rawFile = sink { return "raw" } else { return "stream" } }(),
            rawRecording: { if case .rawFile = sink { return true } else { return false } }(),
            continuous: continuous,
            bufferBudgetBytes: budgetBytes,
            peakBufferedBytes: peakBufferedBytes,
            acceptedSamples: acceptedSamples,
            acceptedImages: acceptedImages,
            bytesStreamed: bytesStreamed,
            rawBytesWritten: rawBytesWritten,
            processLogicalWritesDelta: endWrites.logical >= startWrites.logical ? endWrites.logical - startWrites.logical : 0,
            processDiskIoBytesWrittenDelta: endWrites.disk >= startWrites.disk ? endWrites.disk - startWrites.disk : 0,
            overflowSample: overflowSample
        )
        condition.unlock()
        return stats
    }

    func abort(reason: String) -> Stats {
        recordFailure(reason)
        return finish()
    }

    private func failLocked(_ message: String) {
        if failureMessage == nil {
            failureMessage = message
        }
        if case .socket = sink, !closedDescriptor {
            _ = shutdown(fd, SHUT_RDWR)
        }
        condition.broadcast()
    }

    private func drainLoop() {
        while true {
            condition.lock()
            while head >= queue.count && !closing && failureMessage == nil {
                condition.wait()
            }
            if failureMessage != nil {
                queue.removeAll(keepingCapacity: false)
                head = 0
                bufferedBytes = 0
                freePool.removeAll(keepingCapacity: false)
                freePoolBytes = 0
                closeSinkLocked()
                finished = true
                condition.broadcast()
                condition.unlock()
                return
            }
            if head >= queue.count && closing {
                queue.removeAll(keepingCapacity: false)
                head = 0
                freePool.removeAll(keepingCapacity: false)
                freePoolBytes = 0
                closeSinkLocked()
                finished = true
                condition.broadcast()
                condition.unlock()
                return
            }
            // Clear the queue slot immediately so payload refcount drops to 1 for copy-on-write reuse.
            let nextItem = queue[head]
            queue[head] = nil
            head += 1
            if head >= 64 && head * 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }
            condition.unlock()
            guard let item = nextItem else { continue }

            let (sentBytes, rawBytes, writeError) = writeItem(item)

            condition.lock()
            bytesStreamed += sentBytes
            rawBytesWritten += rawBytes
            if item.byteCount > 0 {
                bufferedBytes = max(0, bufferedBytes - item.byteCount)
                if let payload = item.payload, bufferedBytes + freePoolBytes + item.byteCount <= budgetBytes {
                    freePool.append(payload)
                    freePoolBytes += item.byteCount
                }
            }
            if let writeError {
                failLocked(writeError)
            }
            condition.unlock()
        }
    }

    private func writeItem(_ item: Item) -> (sent: UInt64, raw: UInt64, error: String?) {
        switch sink {
        case .socket(let descriptor):
            if let error = Self.writeAll(descriptor, bytes: item.header) {
                return (0, 0, "Pixel stream write failed: \(error)")
            }
            var sent = UInt64(item.header.count)
            if let payload = item.payload, !payload.isEmpty {
                if let error = Self.writeAll(descriptor, data: payload) {
                    return (sent, 0, "Pixel stream write failed: \(error)")
                }
                sent += UInt64(payload.count)
            }
            return (sent, 0, nil)
        case .rawFile(let descriptor):
            guard let payload = item.payload, !payload.isEmpty else { return (0, 0, nil) }
            if let error = Self.writeAll(descriptor, data: payload) {
                return (0, 0, "Raw pixel write failed: \(error)")
            }
            return (0, UInt64(payload.count), nil)
        }
    }

    private func closeSinkLocked() {
        guard !closedDescriptor else { return }
        closedDescriptor = true
        _ = close(fd)
    }

    static func packHeader(kind: Int, a: Int, b: Int, c: Int, d: Int, flags: Int,
                           payloadBytes: Int, sampleIndex: Int, time: Double, callbackTime: Double) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(48)
        func append<T>(_ value: T) {
            withUnsafeBytes(of: value) { bytes.append(contentsOf: $0) }
        }
        append(Int32(kind).littleEndian)
        append(Int32(a).littleEndian)
        append(Int32(b).littleEndian)
        append(Int32(c).littleEndian)
        append(Int32(d).littleEndian)
        append(Int32(flags).littleEndian)
        append(UInt32(payloadBytes).littleEndian)
        append(UInt32(sampleIndex).littleEndian)
        append(time.bitPattern.littleEndian)
        append(callbackTime.bitPattern.littleEndian)
        return bytes
    }

    private static func writeAll(_ descriptor: Int32, bytes: [UInt8]) -> String? {
        bytes.withUnsafeBytes { writeBuffer(descriptor, $0) }
    }

    private static func writeAll(_ descriptor: Int32, data: Data) -> String? {
        data.withUnsafeBytes { writeBuffer(descriptor, $0) }
    }

    private static func writeBuffer(_ descriptor: Int32, _ buffer: UnsafeRawBufferPointer) -> String? {
        guard let base = buffer.baseAddress else { return nil }
        var offset = 0
        while offset < buffer.count {
            let written = write(descriptor, base + offset, buffer.count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                return String(cString: strerror(errno))
            }
            guard written > 0 else { return "short write" }
            offset += written
        }
        return nil
    }

    static func connectSocket(path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else {
            throw Failure("Pixel socket path too long: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw Failure("Cannot create pixel socket: \(String(cString: strerror(errno)))")
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let reason = String(cString: strerror(errno))
            _ = close(descriptor)
            throw Failure("Cannot connect pixel socket \(path): \(reason)")
        }
        return descriptor
    }

    static func openRawFile(url: URL) throws -> Int32 {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard descriptor >= 0 else {
            throw Failure("Cannot open raw pixel file \(url.path): \(String(cString: strerror(errno)))")
        }
        return descriptor
    }

    static func writeCounters() -> (logical: UInt64, disk: UInt64) {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return (0, 0) }
        return (info.ri_logical_writes, info.ri_diskio_byteswritten)
    }
}

/// Read only this process's editor window. Keep pixel work and transport off the main thread.
private final class WindowSamples: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    let queue = DispatchQueue(label: "minga.bench.window")
    private let handoff: PixelHandoff
    private let sampleCount = Mutex(0)
    private static let secondsPerTick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) * 1e-9
    }()

    init(sink: PixelHandoff.Sink, budgetBytes: Int) {
        self.handoff = PixelHandoff(sink: sink, budgetBytes: budgetBytes, continuous: VisibleTrace.continuous)
    }

    var currentFailure: String? { handoff.currentFailure }

    func recordInput(action: Int, step: Int) -> Double {
        handoff.enqueueInput(action: action, step: step)
    }

    func recordRefresh(timestamp: Double) {
        handoff.enqueueRefresh(timestamp: timestamp)
    }

    func finish() -> PixelHandoff.Stats {
        handoff.finish()
    }

    func abort(reason: String) -> PixelHandoff.Stats {
        handoff.abort(reason: reason)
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
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        return stream
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        handoff.recordFailure("ScreenCaptureKit stream stopped: \(error.localizedDescription)")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let callbackTime = CACurrentMediaTime()
        let index = sampleCount.withLock { current -> Int in
            let assigned = current
            current += 1
            return assigned
        }
        let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
        let status = info?[.status] as? Int ?? -1
        let time = (info?[.displayTime] as? UInt64).map(Self.hostSeconds) ?? 0
        let idle = time > 0 && status == SCFrameStatus.idle.rawValue

        func emitMetadata(width: Int = 0, height: Int = 0, stride: Int = 0) {
            VisibleTrace.record(.pixels(status: status, time: time, width: width, height: height, stride: stride, idle: idle),
                                at: callbackTime, always: true)
            let header = PixelHandoff.packHeader(kind: 0, a: status, b: width, c: height, d: stride,
                                                 flags: idle ? 1 : 0, payloadBytes: 0, sampleIndex: index,
                                                 time: time, callbackTime: callbackTime)
            handoff.enqueueSample(header: header, payload: nil, byteCount: 0)
        }

        guard status == SCFrameStatus.complete.rawValue, time > 0,
              let buffer = sample.imageBuffer, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            emitMetadata()
            return
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            emitMetadata()
            return
        }
        let height = CVPixelBufferGetHeight(buffer)
        let sourceStride = CVPixelBufferGetBytesPerRow(buffer)
        let width: Int
        let outStride: Int
        if VisibleTrace.continuous {
            // Keep the left 160 points at native 2x. Do not copy or send the rest of a Retina window.
            width = min(CVPixelBufferGetWidth(buffer), 320)
            outStride = width * 4
        } else {
            width = CVPixelBufferGetWidth(buffer)
            outStride = sourceStride
        }
        let payloadBytes = outStride * height
        VisibleTrace.record(.pixels(status: status, time: time, width: width, height: height, stride: outStride, idle: false),
                            at: callbackTime, always: true)
        guard var slot = handoff.acquireSlot(byteCount: payloadBytes, sampleIndex: index) else {
            return
        }
        slot.withUnsafeMutableBytes { destination in
            guard let start = destination.baseAddress else { return }
            if VisibleTrace.continuous {
                for row in 0..<height {
                    memcpy(start + row * outStride, base + row * sourceStride, outStride)
                }
            } else {
                memcpy(start, base, payloadBytes)
            }
        }
        let header = PixelHandoff.packHeader(kind: 0, a: status, b: width, c: height, d: outStride,
                                             flags: 0, payloadBytes: payloadBytes, sampleIndex: index,
                                             time: time, callbackTime: callbackTime)
        handoff.enqueueSample(header: header, payload: slot, byteCount: payloadBytes)
    }

    static func hostSeconds(_ ticks: UInt64) -> Double {
        Double(ticks) * secondsPerTick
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
    private var activeSamples: WindowSamples?

    @objc private func tick(_ link: CADisplayLink) {
        if !focused { lostFocus = true }
        VisibleTrace.record(.refresh(timestamp: link.timestamp), always: true)
        activeSamples?.recordRefresh(timestamp: link.timestamp)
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
        let env = ProcessInfo.processInfo.environment
        let pixels = env["MINGA_RESPONSE_PIXELS"] == "1"
        let budgetBytes = env["MINGA_RESPONSE_BUFFER_BYTES"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } ?? PixelHandoff.defaultBudgetBytes
        let samples: WindowSamples?
        if pixels {
            let sink: PixelHandoff.Sink
            if env["MINGA_RESPONSE_RAW_PIXELS"] == "1" {
                sink = .rawFile(try PixelHandoff.openRawFile(url: output.appending(path: "window.bgra")))
            } else if let socketPath = env["MINGA_RESPONSE_PIXEL_SOCKET"], !socketPath.isEmpty {
                sink = .socket(try PixelHandoff.connectSocket(path: socketPath))
            } else {
                throw Failure("Pixel capture requires MINGA_RESPONSE_PIXEL_SOCKET or MINGA_RESPONSE_RAW_PIXELS=1")
            }
            samples = WindowSamples(sink: sink, budgetBytes: budgetBytes)
        } else {
            samples = nil
        }
        let stream: SCStream?
        do {
            activeSamples = samples
            stream = try await samples?.start(id: CGWindowID(window.windowNumber), width: Int(size.width), height: Int(size.height))
        } catch {
            activeSamples = nil
            if let samples {
                let stats = samples.abort(reason: String(describing: error))
                try? JSONEncoder().encode(stats).write(to: output.appending(path: "capture.json"), options: .atomic)
            }
            throw error
        }
        defer { activeSamples = nil }
        do {
            try await Task.sleep(for: .milliseconds(300))
            for (index, action) in actions.enumerated() {
                if let error = samples?.currentFailure { throw Failure(error) }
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
                if let error = samples?.currentFailure { throw Failure(error) }
                guard focused, !lostFocus, window.firstResponder === editor, window.frame.size == size else {
                    throw Failure("Interrupted at action \(index): foreground=\(focused), prior focus loss=\(lostFocus), editor responder=\(window.firstResponder === editor), size=\(window.frame.size)")
                }
                let number = window.windowNumber
                let time = ProcessInfo.processInfo.systemUptime
                func send(_ event: NSEvent, step: Int) {
                    let sent = samples?.recordInput(action: index, step: step) ?? CACurrentMediaTime()
                    VisibleTrace.record(.input(action: index, step: step), at: sent, always: true)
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
        } catch {
            try? await stream?.stopCapture()
            samples?.queue.sync {}
            if let samples {
                let stats = samples.abort(reason: String(describing: error))
                try? JSONEncoder().encode(stats).write(to: output.appending(path: "capture.json"), options: .atomic)
            }
            throw error
        }
        samples?.queue.sync {}
        let captureStats = samples?.finish() ?? PixelHandoff.Stats(
            mode: "none", rawRecording: false, continuous: VisibleTrace.continuous,
            bufferBudgetBytes: 0, peakBufferedBytes: 0, acceptedSamples: 0, acceptedImages: 0,
            bytesStreamed: 0, rawBytesWritten: 0, processLogicalWritesDelta: 0,
            processDiskIoBytesWrittenDelta: 0, overflowSample: nil
        )
        try JSONEncoder().encode(captureStats).write(to: output.appending(path: "capture.json"), options: .atomic)
        if let error = samples?.currentFailure { throw Failure(error) }
        guard !lostFocus, focused else { throw Failure("Foreground lost during capture") }
        try JSONEncoder().encode(VisibleTrace.events.withLock { $0 }).write(to: output.appending(path: "events.json"), options: .atomic)
    }
}
#endif
