import Darwin
import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore

private let warmupIterations = 200
private let measuredIterations = 1_000
private let fixtureRows = 65_536
private let visibleRows = 160
private let overscanRows = 2
private let editIndex = fixtureRows / 2

/// The shared Rust core holding the fixture window: the commit authority the app reads every frame from.
private final class CoreFixture {
    var session = MingaCoreSession()
    /// The rows the last draw prepared, which the renderer keeps across draws, so each edit is prepared as the app prepares it.
    var preparedRows = PreparedRowCache()
    private var frameSeq: UInt32 = 0
    private var edited = false

    /// Commits the 65,536-row window as one keyframe, as the BEAM sends it.
    init() throws {
        let rows = (0..<fixtureRows).map { index in
            let indexText = String(index)
            return GUIVisualRow(
                kind: .normal,
                rowId: UInt64(index + 1),
                bufLine: UInt32(index),
                contentHash: UInt32(index + 1),
                text: "row-" + indexText + " let value = fixture[" + indexText + "]",
                spans: []
            )
        }
        let presentation = GUIScrollPresentation(
            windowId: 1, resetRequired: false,
            anchorTop: UInt32(editIndex - visibleRows / 2), anchorLeft: 0,
            anchorVisualRowOffset: 0,
            visibleStartLine: UInt32(editIndex - visibleRows / 2),
            visibleEndLine: UInt32(editIndex + visibleRows / 2),
            overscanStartLine: UInt32(editIndex - visibleRows / 2 - overscanRows),
            overscanEndLine: UInt32(editIndex + visibleRows / 2 + overscanRows),
            contentEpoch: 7, layoutGeneration: 1
        )
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 7,
            cursorRow: UInt16(visibleRows / 2), cursorCol: 0, cursorShape: .block,
            rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], scrollPresentation: presentation
        )
        // The harness runs on the main thread, as the app's frame commit does.
        let slots = MainActor.assumeIsolated { CommandDispatcher.requiredThemeSlots }
        var theme = Data([OP_GUI_THEME, UInt8(slots.count)])
        for slot in slots { theme.append(contentsOf: [slot, 0x20, 0x20, 0x20]) }
        let status = session.feedData(packet(frameSeq: 1, base: 0, body: theme + WindowWire.encode(content)))
        guard status.framesCommitted == 1 else { throw BenchmarkError.keyframeRefused }
        frameSeq = 1
    }

    /// The next ordinary-edit frame: one row replaced in the middle of the window, alternating its text so every frame changes it.
    func nextEditPacket() -> (payload: Data, packet: Data) {
        edited.toggle()
        let replacement = GUIVisualRow(
            kind: .normal, rowId: UInt64(editIndex + 1), bufLine: UInt32(editIndex),
            contentHash: UInt32(editIndex + (edited ? 2 : 1)),
            text: edited ? "edited production row" : "row-\(editIndex) let value = fixture[\(editIndex)]", spans: []
        )
        let payload = encodeRowsDelta(replacement)
        frameSeq += 1
        return (payload, packet(frameSeq: frameSeq, base: frameSeq - 1, body: payload))
    }

    private func packet(frameSeq: UInt32, base: UInt32, body: Data) -> Data {
        var frame = Data([OP_BEGIN_FRAME])
        appendU32(frameSeq, to: &frame)
        appendU32(base, to: &frame)
        appendU32(1, to: &frame)
        frame.append(body)
        frame.append(OP_COMMIT_FRAME)
        appendU32(frameSeq, to: &frame)
        appendU32(0, to: &frame)
        var framed = Data()
        appendU32(UInt32(frame.count), to: &framed)
        framed.append(frame)
        return framed
    }
}

private func appendU16(_ value: UInt16, to data: inout Data) {
    var encoded = value.bigEndian
    withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
}

private func appendU32(_ value: UInt32, to data: inout Data) {
    var encoded = value.bigEndian
    withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
}

private func appendU64(_ value: UInt64, to data: inout Data) {
    var encoded = value.bigEndian
    withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
}

private func appendSection(_ id: UInt8, body: Data, to data: inout Data) {
    data.append(id)
    appendU32(UInt32(body.count), to: &data)
    data.append(body)
}

private func encodeRowsDelta(_ row: GUIVisualRow) -> Data {
    var header = Data()
    appendU16(1, to: &header)
    appendU32(7, to: &header)
    header.append(1)
    appendU16(UInt16(visibleRows / 2), to: &header)
    appendU16(0, to: &header)
    header.append(CursorShape.block.rawValue)
    appendU16(0, to: &header)

    var rowBody = Data()
    rowBody.append(row.rowType.rawValue)
    appendU64(row.rowId, to: &rowBody)
    appendU32(row.bufLine, to: &rowBody)
    appendU32(row.contentHash, to: &rowBody)
    appendU32(UInt32(row.sourceLineCount), to: &rowBody)
    let text = Data(row.text.utf8)
    appendU32(UInt32(text.count), to: &rowBody)
    rowBody.append(text)
    appendU16(0, to: &rowBody) // spans
    appendU16(0, to: &rowBody) // inline objects

    var splices = Data()
    appendU32(UInt32(fixtureRows), to: &splices)
    appendU32(UInt32(fixtureRows), to: &splices)
    appendU32(1, to: &splices)
    appendU32(UInt32(editIndex), to: &splices)
    appendU32(1, to: &splices)
    appendU32(1, to: &splices)
    splices.append(1)
    splices.append(rowBody)

    var payload = Data([OP_GUI_WINDOW_ROWS_DELTA, 2])
    appendSection(0x01, body: header, to: &payload)
    appendSection(0x0B, body: splices, to: &payload)
    return payload
}

/// Decode and apply, as the app does for one A2 frame: Swift decodes the delta the reader thread hands it, the core settles the frame, and the window is read back from the committed snapshot.
private func decodeAndApply(_ fixture: CoreFixture, _ edit: (payload: Data, packet: Data)) throws -> CommittedWindow {
    let (command, size) = try decodeCommand(data: edit.payload, offset: 0)
    guard size == edit.payload.count, let command, case .guiWindowRowsDelta = command else {
        throw BenchmarkError.invalidDelta
    }
    guard fixture.session.feedData(edit.packet).framesCommitted == 1,
          let projection = MingaWindowProjection(snapshot: fixture.session.editorSnapshot(), windowID: 1) else {
        throw BenchmarkError.deltaRefused
    }
    return CommittedWindow(projection: projection)
}

private func prepareVisibleCommands(_ window: CommittedWindow, _ fixture: CoreFixture) -> RenderPreparationResult {
    RenderRowPreparation.prepare(
        window: window,
        fallbackVisibleRows: visibleRows,
        overscanRows: overscanRows,
        scrollLeft: Int(window.scrollLeft),
        viewportCols: 160,
        cache: &fixture.preparedRows
    )
}

private func consumePreparedCommands(_ prepared: RenderPreparationResult) -> UInt64 {
    prepared.commands.reduce(UInt64(prepared.decorationsVisited)) { value, command in
        value &+ command.row.rowId &+ UInt64(command.row.textByteCount)
            &+ UInt64(command.row.spans.count) &+ UInt64(command.gutterBufferLine)
    }
}

private func threadCPUTimeNanoseconds() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
}

private func requireInteractiveQoS() {
    let result = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    guard result == 0 else {
        FileHandle.standardError.write(Data("error: unable to set interactive benchmark QoS (\(result))\n".utf8))
        exit(2)
    }
}

private func elapsedMs(_ body: () throws -> Void) rethrows -> Double {
    let start = threadCPUTimeNanoseconds()
    try body()
    return Double(threadCPUTimeNanoseconds() - start) / 1_000_000.0
}

private func percentile(_ samples: [Double], _ ratio: Double) -> Double {
    let sorted = samples.sorted()
    let index = min(max(Int((Double(sorted.count) * ratio).rounded(.up)) - 1, 0), sorted.count - 1)
    return sorted[index]
}

private func measureBatch(_ fixture: CoreFixture, sink: inout UInt64) throws -> RenderPerformanceMeasurement {
    for _ in 0..<warmupIterations {
        let window = try decodeAndApply(fixture, fixture.nextEditPacket())
        _ = consumePreparedCommands(prepareVisibleCommands(window, fixture))
    }

    var decodeSamples: [Double] = []
    var preparationSamples: [Double] = []
    var combinedSamples: [Double] = []
    decodeSamples.reserveCapacity(measuredIterations)
    preparationSamples.reserveCapacity(measuredIterations)
    combinedSamples.reserveCapacity(measuredIterations)

    for _ in 0..<measuredIterations {
        let edit = fixture.nextEditPacket()
        var window: CommittedWindow?
        decodeSamples.append(try elapsedMs { window = try decodeAndApply(fixture, edit) })
        guard let window else { throw BenchmarkError.deltaRefused }
        preparationSamples.append(elapsedMs {
            sink &+= consumePreparedCommands(prepareVisibleCommands(window, fixture))
        })
        let combinedEdit = fixture.nextEditPacket()
        combinedSamples.append(try elapsedMs {
            let combinedWindow = try decodeAndApply(fixture, combinedEdit)
            sink &+= consumePreparedCommands(prepareVisibleCommands(combinedWindow, fixture))
        })
    }

    return RenderPerformanceMeasurement(
        decodeApplyP50Ms: percentile(decodeSamples, 0.50),
        decodeApplyP95Ms: percentile(decodeSamples, 0.95),
        commandPreparationP50Ms: percentile(preparationSamples, 0.50),
        commandPreparationP95Ms: percentile(preparationSamples, 0.95),
        combinedP50Ms: percentile(combinedSamples, 0.50),
        combinedP95Ms: percentile(combinedSamples, 0.95)
    )
}

private func summary(_ measurement: RenderPerformanceMeasurement) -> String {
    String(
        format: "decode+apply p50 %.3fms p95 %.3fms | command-prep p50 %.3fms p95 %.3fms | combined p50 %.3fms p95 %.3fms",
        measurement.decodeApplyP50Ms,
        measurement.decodeApplyP95Ms,
        measurement.commandPreparationP50Ms,
        measurement.commandPreparationP95Ms,
        measurement.combinedP50Ms,
        measurement.combinedP95Ms
    )
}

enum BenchmarkError: Error { case invalidDelta, keyframeRefused, deltaRefused }

private enum BenchmarkMode {
    case baseline(URL)
    case measurementOutput(URL)
    case comparison(base: [URL], head: [URL], output: URL?)
}

private func usage() -> Never {
    let message = """
    usage: minga-render-performance <baseline.json>
           minga-render-performance --measurement-output <measurement.json> --absolute-only
           minga-render-performance --compare [--comparison-output <comparison.json>] --base <measurement.json>... --head <measurement.json>...
    """
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(2)
}

private func parseMode(_ arguments: [String]) -> BenchmarkMode {
    if arguments.count == 1, arguments[0].hasPrefix("--") == false {
        return .baseline(URL(fileURLWithPath: arguments[0]))
    }
    if arguments.count == 3, arguments[0] == "--measurement-output",
       arguments[2] == "--absolute-only" {
        return .measurementOutput(URL(fileURLWithPath: arguments[1]))
    }
    guard arguments.first == "--compare" else { usage() }

    var base: [URL] = []
    var head: [URL] = []
    var output: URL?
    var index = 1
    while index < arguments.count {
        guard index + 1 < arguments.count else { usage() }
        let value = URL(fileURLWithPath: arguments[index + 1])
        switch arguments[index] {
        case "--base": base.append(value)
        case "--head": head.append(value)
        case "--comparison-output":
            guard output == nil else { usage() }
            output = value
        default: usage()
        }
        index += 2
    }
    return .comparison(base: base, head: head, output: output)
}

private func emitFailures(_ failures: [String]) {
    for failure in failures {
        FileHandle.standardError.write(Data("error: \(failure)\n".utf8))
    }
}

private func collectMeasurement() throws -> RenderPerformanceMeasurement {
    requireInteractiveQoS()
    let fixture = try CoreFixture()
    var sink: UInt64 = 0
    var batches: [RenderPerformanceMeasurement] = []
    batches.reserveCapacity(RenderPerformanceGate.requiredBatchCount)

    for index in 0..<RenderPerformanceGate.requiredBatchCount {
        let batch = try measureBatch(fixture, sink: &sink)
        batches.append(batch)
        let batchOutput = try JSONEncoder().encode(batch)
        print("batch=\(index + 1) \(String(decoding: batchOutput, as: UTF8.self))")
        print("batch=\(index + 1) \(summary(batch))")
    }

    let measurement = try RenderPerformanceGate.aggregate(measurements: batches)
    let output = try JSONEncoder().encode(measurement)
    print(String(decoding: output, as: UTF8.self))
    print("aggregate \(summary(measurement))")
    print("fixture=resident-ordinary-edit-v2 path=core-apply clock=thread_cpu rows=\(fixtureRows) visible=\(visibleRows) overscan=\(overscanRows * 2) batches=\(RenderPerformanceGate.requiredBatchCount) warmup_per_batch=\(warmupIterations) iterations_per_batch=\(measuredIterations) compiler=swiftc-O os=\(ProcessInfo.processInfo.operatingSystemVersionString) sink=\(sink)")
    return measurement
}

private func decodeMeasurements(_ urls: [URL]) throws -> [RenderPerformanceMeasurement] {
    try urls.map { url in
        try JSONDecoder().decode(RenderPerformanceMeasurement.self, from: Data(contentsOf: url))
    }
}

private let mode = parseMode(Array(CommandLine.arguments.dropFirst()))
switch mode {
case .baseline(let baselineURL):
    let measurement = try collectMeasurement()
    let baseline = try JSONDecoder().decode(
        RenderPerformanceBaseline.self,
        from: Data(contentsOf: baselineURL)
    )
    let failures = RenderPerformanceGate.failures(measurement: measurement, baseline: baseline)
    emitFailures(failures)
    if !failures.isEmpty { exit(1) }

case .measurementOutput(let outputURL):
    let measurement = try collectMeasurement()
    let output = try JSONEncoder().encode(measurement)
    try output.write(to: outputURL, options: .atomic)
    let failures = RenderPerformanceGate.absoluteFailures(measurement: measurement)
    emitFailures(failures)
    if !failures.isEmpty { exit(1) }

case .comparison(let baseURLs, let headURLs, let outputURL):
    let baseMeasurements = try decodeMeasurements(baseURLs)
    let headMeasurements = try decodeMeasurements(headURLs)
    let comparison = try? RenderPerformanceGate.pairedComparison(
        baseMeasurements: baseMeasurements,
        headMeasurements: headMeasurements
    )
    if let comparison {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let output = try encoder.encode(comparison)
        print(String(decoding: output, as: UTF8.self))
        print("paired combined p50 median ratio \(String(format: "%.3f", comparison.medianCombinedP50Ratio))x across \(comparison.pairCount) pairs")
        print("base median \(summary(comparison.medianBaseMeasurement))")
        print("HEAD median \(summary(comparison.medianHeadMeasurement))")
        if let outputURL { try output.write(to: outputURL, options: .atomic) }
    }
    let failures = RenderPerformanceGate.pairedFailures(
        baseMeasurements: baseMeasurements,
        headMeasurements: headMeasurements
    )
    emitFailures(failures)
    if !failures.isEmpty { exit(1) }
}
