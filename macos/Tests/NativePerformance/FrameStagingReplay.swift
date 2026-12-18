import Darwin
import Foundation
import MingaCore
import MingaProtocol
import MingaUI
import os

/// One replayed workload's main-thread dispatch cost per committed frame (#3652).
///
/// The replay feeds packets captured from a real Editor (`bench/frame_staging_capture.exs`) through the production `CommandDispatcher` and the shared Rust core that decides each commit and holds the agent transcript. Each packet is framed by the core and prepared by the dispatcher's `FramePreparer` before timing, as the protocol reader does off the main thread (#5804), so each sample covers only the main thread's turn: installing what the reader settled, assigning what it prepared, writing the status and the post-commit callbacks. The preparation is timed apart, as the reader thread's work. The `FrameStage`, `FrameFreeze`, and `FramePublish` signposts split that work when Instruments records the run.
struct FrameStagingReplayMeasurement: Codable {
    let workload: String
    let measuredPackets: Int
    let measuredFrames: Int
    let measuredPacketBytes: Int
    let dispatchCPUP50Ms: Double
    let dispatchCPUP95Ms: Double
    let dispatchWallP50Ms: Double
    let dispatchWallP95Ms: Double
    let dispatchCPUSamplesMs: [Double]
    let sampleFrameSeqs: [UInt32]
    let sampleFullTranscriptReplace: [Bool]
    let signpostsEnabled: Bool
    let revision: String
    /// The reader thread's preparation of each measured packet that settled a frame, untimed in the dispatch samples.
    let prepareCPUP50Ms: Double
    let prepareCPUP95Ms: Double
    /// Prepared packets the dispatcher could not install and settled the ordinary way (#5804); zero in normal operation.
    let preparedFallbacks: Int
    /// Packets that reached the dispatcher unprepared and were prepared on the main thread; zero when the replay prepares every packet as the reader thread does.
    let preparedOnMain: Int
}

/// Dispatches the packet and releases it before returning, so the timed turn includes freeing it (the core's deliveries, each step's settled state and the prepared publications), as the protocol handoff's consume closure does on the main thread.
@MainActor
@inline(never)
private func dispatchReleasing(_ slot: inout InboundPacket?, to dispatcher: CommandDispatcher) {
    guard let packet = slot else { return }
    slot = nil
    dispatcher.dispatch(packet)
}

struct FrameStagingManifest: Decodable {
    let workload: String
    let measureFromPacket: Int

    enum CodingKeys: String, CodingKey {
        case workload
        case measureFromPacket = "measure_from_packet"
    }
}

func readCapturedPackets(_ url: URL) throws -> [Data] {
    let bytes = try Data(contentsOf: url)
    var packets: [Data] = []
    var offset = bytes.startIndex
    while offset < bytes.endIndex {
        precondition(bytes.endIndex - offset >= 4, "truncated packet length in \(url.path)")
        var length = 0
        for index in 0..<4 { length = (length << 8) | Int(bytes[offset + index]) }
        let start = offset + 4
        precondition(bytes.endIndex - start >= length, "truncated packet payload in \(url.path)")
        packets.append(bytes.subdata(in: start..<(start + length)))
        offset = start + length
    }
    return packets
}

private func replayPercentile(_ samples: [Double], _ ratio: Double) -> Double {
    let sorted = samples.sorted()
    let index = min(max(Int((Double(sorted.count) * ratio).rounded(.up)) - 1, 0), sorted.count - 1)
    return sorted[index]
}

/// Replays one capture and writes its measurement. Fails if any captured frame is rejected, because a rejected frame would measure recovery instead of the workload.
@MainActor
func runFrameStagingReplay(capturePath: String, manifestPath: String, outputURL: URL) throws {
    let manifest = try JSONDecoder().decode(
        FrameStagingManifest.self, from: Data(contentsOf: URL(fileURLWithPath: manifestPath))
    )
    let packets = try readCapturedPackets(URL(fileURLWithPath: capturePath))
    precondition(manifest.measureFromPacket < packets.count, "capture has no measured packets")
    let framer = RecordedPacketFramer()
    // The core's framer reads each packet for delivery before timing, as the reader thread does.
    let inbound = packets.map { framer.packet($0) }

    let guiState = GUIState()
    let core = EditorCoreSession { _ in }
    let dispatcher = CommandDispatcher(
        cols: 220, rows: 60, guiState: guiState,
        frameAuthority: core, applicationEffectSink: { _ in }
    )
    var rejections: [FrameTransactionResult] = []
    var applied: [UInt32] = []
    dispatcher.onTransactionResult = { result in
        if case .applied(_, let frameSeq) = result {
            applied.append(frameSeq)
            return
        }
        rejections.append(result)
    }

    var cpuSamples: [Double] = []
    var wallSamples: [Double] = []
    var frameSeqs: [UInt32] = []
    var fullReplace: [Bool] = []
    var prepareSamples: [Double] = []
    var measuredFrames = 0
    var measuredBytes = 0
    var conversation = core.conversationSnapshot()
    for (index, framed) in inbound.enumerated() {
        applied.removeAll(keepingCapacity: true)
        // The reader thread prepares the packet after the main thread consumed the one before (the one-slot handoff), so it is prepared here, between dispatches, and not timed as main-thread work.
        let prepareStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var packet: InboundPacket? = InboundPacket(
            deliveries: framed.deliveries, prepared: dispatcher.preparer.prepare(framed.deliveries), packetBytes: framed.packetBytes
        )
        let prepareEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let wallStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        dispatchReleasing(&packet, to: dispatcher)
        let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let wallEnd = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        // Read after the timed work: the core's committed conversation says whether the packet replaced the agent transcript, because a full replace shares no message with the transcript before it.
        let previous = conversation
        conversation = core.conversationSnapshot()
        guard index >= manifest.measureFromPacket else { continue }
        measuredBytes += packets[index].count
        guard let lastFrameSeq = applied.last else { continue }
        measuredFrames += applied.count
        frameSeqs.append(lastFrameSeq)
        fullReplace.append(conversation.map { current in
            current.transcript(.main) != nil && !current.hasSameTranscript(.main, as: previous)
                && current.transcriptOverlap(.main, with: previous).kept == 0
        } ?? false)
        cpuSamples.append(Double(cpuEnd - cpuStart) / 1_000_000)
        prepareSamples.append(Double(prepareEnd - prepareStart) / 1_000_000)
        wallSamples.append(Double(wallEnd - wallStart) / 1_000_000)
    }
    precondition(rejections.isEmpty, "replay rejected frames: \(rejections.prefix(3))")

    precondition(!cpuSamples.isEmpty, "capture has no measured committed frames")

    let measurement = FrameStagingReplayMeasurement(
        workload: manifest.workload,
        measuredPackets: packets.count - manifest.measureFromPacket,
        measuredFrames: measuredFrames,
        measuredPacketBytes: measuredBytes,
        dispatchCPUP50Ms: replayPercentile(cpuSamples, 0.50),
        dispatchCPUP95Ms: replayPercentile(cpuSamples, 0.95),
        dispatchWallP50Ms: replayPercentile(wallSamples, 0.50),
        dispatchWallP95Ms: replayPercentile(wallSamples, 0.95),
        dispatchCPUSamplesMs: cpuSamples,
        sampleFrameSeqs: frameSeqs,
        sampleFullTranscriptReplace: fullReplace,
        // The frame signposts use `renderLog`; reading it directly keeps this file buildable against a base revision without them.
        signpostsEnabled: OSSignposter(logHandle: renderLog).isEnabled,
        revision: ProcessInfo.processInfo.environment["MINGA_BENCHMARK_REVISION"] ?? "unknown",
        prepareCPUP50Ms: replayPercentile(prepareSamples, 0.50),
        prepareCPUP95Ms: replayPercentile(prepareSamples, 0.95),
        preparedFallbacks: dispatcher.preparedFallbackCount,
        preparedOnMain: dispatcher.preparedOnMainCount
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(measurement).write(to: outputURL, options: .atomic)
    let summary = String(
        format: "workload=%@ frames=%d dispatch_cpu_p50_ms=%.4f dispatch_cpu_p95_ms=%.4f prepare_cpu_p50_ms=%.4f prepared_fallbacks=%d prepared_on_main=%d signposts=%@\n",
        measurement.workload, measurement.measuredFrames,
        measurement.dispatchCPUP50Ms, measurement.dispatchCPUP95Ms, measurement.prepareCPUP50Ms, measurement.preparedFallbacks, measurement.preparedOnMain,
        measurement.signpostsEnabled ? "enabled" : "disabled"
    )
    FileHandle.standardOutput.write(Data(summary.utf8))
}
