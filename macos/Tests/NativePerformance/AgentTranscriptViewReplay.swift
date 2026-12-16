import AppKit
import Darwin
import Foundation
import MingaCore
import MingaProtocol
import MingaUI
import SwiftUI

/// Hosted Agent transcript view cost per committed transcript frame (#3572).
///
/// The replay hosts the shipping `AgentChatView` in an `NSHostingView` inside an offscreen window, seeds a resident transcript of a fixed size in the shared Rust core, focuses an unfinished composer draft, and then sends one transcript operation per frame as a whole BEAM packet. The packet is framed and decoded before timing, as the reader thread does. Each frame records main-thread CPU separately for preparation (the dispatcher's settlement: the core's commit, the transcript read from the core and published), for the SwiftUI update that `layoutSubtreeIfNeeded()` forces, and for the window display pass. No provider or BEAM is involved.
struct AgentTranscriptViewReplayMeasurement: Codable {
    let scenario: String
    let geometry: String
    let residentMessages: Int
    let warmupFrames: Int
    let measuredFrames: Int
    let processCPUMicroseconds: Int
    let prepareCPUSamplesMs: [Double]
    let updateCPUSamplesMs: [Double]
    let displayCPUSamplesMs: [Double]
    let firstFramePrepareCPUMs: Double
    let firstFrameUpdateCPUMs: Double
    let firstFrameDisplayCPUMs: Double
    let unobservedFrames: Int
    let enumeratedArrayBuildMs: Double
    let indexedIdentityPassMs: Double
    let revision: String
}

@MainActor
private final class RevisionObservations {
    var count = 0
}

/// Counts processed transcript revisions so each frame proves that SwiftUI ran the update transaction.
private struct TranscriptRevisionProbe: View {
    let state: AgentChatState
    let observations: RevisionObservations

    var body: some View {
        Color.clear.onChange(of: state.transcriptRevision) { _, _ in
            observations.count += 1
        }
    }
}

private func replayMessage(_ id: Int) -> ChatMessageEntry {
    let beamId = id + 1
    switch id % 4 {
    case 0:
        return .user(id: beamId, text: "Please update module \(id) so the parser keeps its spans.")
    case 2:
        return .toolCall(
            id: beamId, name: "edit_file", summary: "lib/minga/module_\(id).ex", status: 1, isError: false,
            collapsed: true, autoApprovedScope: 0, durationMs: 12,
            result: "Updated lib/minga/module_\(id).ex", previewKind: 0, previewLines: []
        )
    default:
        return .assistant(id: beamId, text: "Updated module \(id). The parser now keeps highlight spans across edits.")
    }
}

private func streamingMessage(id: Int, words: Int) -> ChatMessageEntry {
    var text = "Streaming reply"
    for word in 0..<words { text += " word\(word)" }
    return .assistant(id: id + 1, text: text)
}

private func cpuMilliseconds(_ start: UInt64) -> Double {
    Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
}

private func processCPUMicroseconds() -> Int {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Int(usage.ru_utime.tv_sec) * 1_000_000 + Int(usage.ru_utime.tv_usec)
    let system = Int(usage.ru_stime.tv_sec) * 1_000_000 + Int(usage.ru_stime.tv_usec)
    return user + system
}

/// Runs one scenario and writes its measurement.
@MainActor
func runAgentTranscriptViewReplay(
    outputURL: URL,
    residentMessages: Int,
    geometry: String,
    scenario: String,
    measuredFrames: Int,
    warmupFrames: Int
) throws {
    precondition(scenario == "file_change" || scenario == "stream", "scenario must be file_change or stream")
    let size: CGSize
    switch geometry {
    case "default": size = CGSize(width: 900, height: 820)
    case "narrow": size = CGSize(width: 420, height: 820)
    default: preconditionFailure("geometry must be default or narrow")
    }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)

    let guiState = GUIState()
    let dispatcher = CommandDispatcher(
        cols: 220, rows: 60, guiState: guiState,
        frameAuthority: EditorCoreSession { _ in }, applicationEffectSink: { _ in }
    )
    var rejections = 0
    dispatcher.onTransactionResult = { result in
        if case .applied = result { return }
        rejections += 1
    }
    let framer = RecordedPacketFramer()
    var frameSeq: UInt32 = 1
    func packet(_ command: Data) -> InboundPacket {
        frameSeq += 1
        return framer.packet(TranscriptWire.frame(frameSeq: frameSeq, base: frameSeq - 1, themeSlots: [], command))
    }

    let state = guiState.agentChatState
    var seed: [ChatMessageEntry] = []
    seed.reserveCapacity(residentMessages + 1)
    for id in 0..<residentMessages { seed.append(replayMessage(id)) }
    var nextId = residentMessages
    if scenario == "stream" {
        seed.append(streamingMessage(id: nextId, words: 1))
    }
    // The chat chrome (thinking, with an unfinished draft focused in Insert mode) and the seeded transcript arrive in the keyframe.
    var chat = Data([OP_GUI_AGENT_CHAT, 4])
    func section(_ id: UInt8, _ payload: [UInt8]) {
        chat.append(id)
        chat.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        chat.append(contentsOf: payload)
    }
    func string16(_ text: String) -> [UInt8] { [UInt8(text.utf8.count >> 8), UInt8(text.utf8.count & 0xFF)] + Array(text.utf8) }
    section(0x01, [1, AgentStatus.thinking.rawValue])
    section(0x02, string16("test-model"))
    section(0x03, string16("unfinished draft") + [1, 0, 0, 0, 16, EditorMode.insert.rawValue, 1])
    section(0x08, string16("medium"))
    dispatcher.dispatch(framer.packet(TranscriptWire.frame(
        frameSeq: 1, base: 0, themeSlots: CommandDispatcher.requiredThemeSlots,
        chat + TranscriptWire.agentTranscript(.fullReplace, epoch: 1, seed)
    )))
    precondition(rejections == 0 && state.messages.count == seed.count && state.prompt == "unfinished draft", "replay seed must publish")

    let observations = RevisionObservations()
    let root = AgentChatView(state: state, isInsertMode: true, sendAction: { _ in })
        .environment(\.themeColors, ThemeColors())
        .background(TranscriptRevisionProbe(state: state, observations: observations))
    let hostingView = NSHostingView(rootView: AnyView(root))
    hostingView.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: hostingView.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = hostingView
    hostingView.layoutSubtreeIfNeeded()
    window.displayIfNeeded()

    let targetCount = max(residentMessages, 1)
    var words = 1
    var prepareSamples: [Double] = []
    var updateSamples: [Double] = []
    var displaySamples: [Double] = []
    var firstFrame: (Double, Double, Double)?
    var unobserved = 0
    var processStart = 0

    for frame in 0..<(warmupFrames + measuredFrames) {
        if frame == warmupFrames { processStart = processCPUMicroseconds() }
        let current = state.messages.count
        let next: InboundPacket
        if scenario == "stream" {
            words += 1
            next = packet(TranscriptWire.agentTranscript(
                .append(trimFront: 0, baseCount: UInt32(current - 1)), epoch: 1,
                [streamingMessage(id: residentMessages, words: words)]
            ))
        } else {
            let trimFront = current >= targetCount ? 1 : 0
            next = packet(TranscriptWire.agentTranscript(
                .append(trimFront: UInt32(trimFront), baseCount: UInt32(current - trimFront)), epoch: 1,
                [replayMessage(nextId)]
            ))
            nextId += 1
        }
        let observedBefore = observations.count
        let prepareStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        dispatcher.dispatch(next)
        let prepare = cpuMilliseconds(prepareStart)
        let updateStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        hostingView.layoutSubtreeIfNeeded()
        let update = cpuMilliseconds(updateStart)
        let displayStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        window.displayIfNeeded()
        let display = cpuMilliseconds(displayStart)
        if observations.count == observedBefore { unobserved += 1 }
        if firstFrame == nil { firstFrame = (prepare, update, display) }
        guard frame >= warmupFrames else { continue }
        prepareSamples.append(prepare)
        updateSamples.append(update)
        displaySamples.append(display)
    }
    precondition(rejections == 0, "replay frames must apply")
    let processCPU = processCPUMicroseconds() - processStart

    // Reference costs on the final snapshot: the eager tuple array that the original view body builds, and one indexed identity read per resident entry.
    let messages = state.messages
    var start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    let array = Array(messages.enumerated())
    let arrayMs = cpuMilliseconds(start)
    precondition(array.count == messages.count)
    start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    var identitySum = 0
    var index = messages.startIndex
    while index < messages.endIndex {
        identitySum &+= messages[index].id
        index = messages.index(after: index)
    }
    let identityMs = cpuMilliseconds(start)
    precondition(identitySum != -1)

    window.orderOut(nil)
    window.contentView = nil
    hostingView.rootView = AnyView(EmptyView())

    let first = firstFrame ?? (0, 0, 0)
    let measurement = AgentTranscriptViewReplayMeasurement(
        scenario: scenario,
        geometry: geometry,
        residentMessages: residentMessages,
        warmupFrames: warmupFrames,
        measuredFrames: measuredFrames,
        processCPUMicroseconds: processCPU,
        prepareCPUSamplesMs: prepareSamples,
        updateCPUSamplesMs: updateSamples,
        displayCPUSamplesMs: displaySamples,
        firstFramePrepareCPUMs: first.0,
        firstFrameUpdateCPUMs: first.1,
        firstFrameDisplayCPUMs: first.2,
        unobservedFrames: unobserved,
        enumeratedArrayBuildMs: arrayMs,
        indexedIdentityPassMs: identityMs,
        revision: ProcessInfo.processInfo.environment["MINGA_BENCHMARK_REVISION"] ?? "unknown"
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(measurement).write(to: outputURL, options: .atomic)
    let updateSorted = updateSamples.sorted()
    let p50 = updateSorted.isEmpty ? 0 : updateSorted[updateSorted.count / 2]
    let summary = "scenario=\(scenario) geometry=\(geometry) messages=\(residentMessages) frames=\(measuredFrames) process_cpu_us=\(processCPU) update_p50_ms=\(p50) unobserved=\(unobserved) array_ms=\(arrayMs) identity_ms=\(identityMs)\n"
    FileHandle.standardOutput.write(Data(summary.utf8))
}
