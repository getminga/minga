import Darwin
import Foundation
import MingaCore
import MingaProtocol
import MingaUI
import os

/// One replayed workload's main-thread dispatch cost per committed frame (#3652).
///
/// The replay feeds packets captured from a real Editor (`bench/frame_staging_capture.exs`) through the production `CommandDispatcher` and the shared Rust core that decides each commit and holds the agent transcript. Packets are framed by the core before timing, as the protocol reader does off the main thread, so each sample covers only the main-thread work: the core's settlement, the publication of what it committed (the transcript read from the core included), and the post-commit callbacks. The `FrameStage`, `FrameFreeze`, and `FramePublish` signposts split that work when Instruments records the run.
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
    var measuredFrames = 0
    var measuredBytes = 0
    var conversation = core.conversationSnapshot()
    for (index, packet) in inbound.enumerated() {
        applied.removeAll(keepingCapacity: true)
        let wallStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        dispatcher.dispatch(packet)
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
        revision: ProcessInfo.processInfo.environment["MINGA_BENCHMARK_REVISION"] ?? "unknown"
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(measurement).write(to: outputURL, options: .atomic)
    let summary = String(
        format: "workload=%@ frames=%d dispatch_cpu_p50_ms=%.4f dispatch_cpu_p95_ms=%.4f signposts=%@\n",
        measurement.workload, measurement.measuredFrames,
        measurement.dispatchCPUP50Ms, measurement.dispatchCPUP95Ms,
        measurement.signpostsEnabled ? "enabled" : "disabled"
    )
    FileHandle.standardOutput.write(Data(summary.utf8))
}
