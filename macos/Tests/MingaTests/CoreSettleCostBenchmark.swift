import Darwin
import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI
import Testing

/// Measures what the shared Rust core adds per frame, on the reader thread and on the main thread.
///
/// Reader thread: main's reader framed each packet by its length prefix and ran the Swift decoder; this branch's reader also runs the core's framer, which decodes the packet into deliveries. Both are timed per packet: the Swift decode alone (main) and the Rust framer plus the Swift decode (this branch).
///
/// Main thread: each packet is dispatched twice in fresh dispatchers: once with `LocalPreviewFrameAuthority` (Swift staging, freeze and publish only, the pre-#5802 cost) and once with `EditorCoreSession` (the same work plus the core's receive, commit decision and status). Framing and both decodes happen on the reader thread in the app, so they are done before the timed dispatch in both modes.
///
/// The ordinary unit run replays the conformance corpus once to keep the measurement working, and reports nothing: a skipped test fails that run. `scripts/bench_core_settle_cost` sets `MINGA_CORE_SETTLE_BENCH`, builds with optimization and runs the full measurement; set `MINGA_FRAME_STAGING_CAPTURES` to a directory written by `bench/frame_staging_capture.exs` to add the scroll, typing and agent-stream workloads to the conformance corpus.
@Suite("Core settle cost benchmark", .serialized)
@MainActor
struct CoreSettleCostBenchmark {
    private struct Workload {
        let name: String
        /// Each replay is one independent packet sequence that starts from a fresh dispatcher.
        let replays: [[Data]]
        /// Packets before this index in each replay build state and are not measured.
        let measureFrom: Int
        let rounds: Int
    }

    private struct Samples {
        var cpu: [Double] = []
        var wall: [Double] = []
    }

    private static let measuring = ProcessInfo.processInfo.environment["MINGA_CORE_SETTLE_BENCH"] != nil

    private static func corpusWorkload() throws -> Workload {
        let replays = try conformanceSwiftEntries.filter { $0.category != "pixels" }.map { entry in
            try ConformanceCorpus.loadSteps(entry.file).flatMap { step -> [Data] in
                var packets: [Data] = []
                if let encoded = step["payload_base64"] as? String, let payload = Data(base64Encoded: encoded) {
                    packets.append(payload)
                }
                for encoded in step["after_commands_base64"] as? [String] ?? [] {
                    if let bytes = Data(base64Encoded: encoded) { packets.append(bytes) }
                }
                return packets
            }
        }
        return Workload(name: "conformance-corpus", replays: replays, measureFrom: 0, rounds: measuring ? 40 : 1)
    }

    private static func captureWorkloads() throws -> [Workload] {
        guard measuring, let directory = ProcessInfo.processInfo.environment["MINGA_FRAME_STAGING_CAPTURES"] else { return [] }
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        return try ["scroll", "typing", "agent_stream"].compactMap { name in
            let packetsURL = root.appendingPathComponent("\(name).packets")
            let manifestURL = root.appendingPathComponent("\(name).json")
            guard FileManager.default.fileExists(atPath: packetsURL.path) else { return nil }
            let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
            let measureFrom = manifest?["measure_from_packet"] as? Int ?? 0
            return Workload(name: name, replays: [try readPackets(packetsURL)], measureFrom: measureFrom, rounds: 5)
        }
    }

    private static func readPackets(_ url: URL) throws -> [Data] {
        let bytes = try Data(contentsOf: url)
        var packets: [Data] = []
        var offset = bytes.startIndex
        while bytes.endIndex - offset >= 4 {
            let length = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            let start = offset + 4
            packets.append(bytes.subdata(in: start..<(start + length)))
            offset = start + length
        }
        return packets
    }

    private static func commits(_ packet: InboundPacket) -> Bool {
        guard case .frame(let frame) = packet.decoded else { return false }
        return frame.commands.contains { if case .commitFrame = $0.command { true } else { false } }
    }

    /// Replays one packet sequence through a fresh dispatcher and appends the cost of each measured packet that commits a frame.
    private static func replay(_ payloads: [Data], measureFrom: Int, core: Bool, into samples: inout Samples) {
        let framer = RecordedPacketFramer()
        let packets = payloads.map { framer.packet($0) }
        let authority: FrameCommitAuthority = core ? EditorCoreSession() : LocalPreviewFrameAuthority()
        let dispatcher = CommandDispatcher(
            cols: 220, rows: 60, guiState: GUIState(), frameAuthority: authority, applicationEffectSink: { _ in }
        )
        for (index, packet) in packets.enumerated() {
            let wallStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            dispatcher.dispatch(packet)
            let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let wallEnd = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard index >= measureFrom, commits(packet) else { continue }
            samples.cpu.append(Double(cpuEnd - cpuStart) / 1_000)
            samples.wall.append(Double(wallEnd - wallStart) / 1_000)
        }
    }

    private static func percentile(_ sorted: [Double], _ ratio: Double) -> Double {
        sorted[min(max(Int((Double(sorted.count) * ratio).rounded(.up)) - 1, 0), sorted.count - 1)]
    }

    private static func summary(_ values: [Double]) -> (p50: Double, p95: Double, max: Double) {
        let sorted = values.sorted()
        return (percentile(sorted, 0.50), percentile(sorted, 0.95), sorted.last ?? 0)
    }

    private static func line(_ workload: String, _ clock: String, swift: [Double], core: [Double]) -> String {
        let s = summary(swift)
        let c = summary(core)
        func cell(_ a: Double, _ b: Double) -> String {
            String(format: "%.1f -> %.1f us (%+.1f us, %+.1f%%)", a, b, b - a, a > 0 ? (b - a) / a * 100 : 0)
        }
        return "\(workload) \(clock) frames=\(swift.count) p50 \(cell(s.p50, c.p50)) | p95 \(cell(s.p95, c.p95)) | max \(cell(s.max, c.max))"
    }

    /// Times the reader thread's work for each packet that commits a frame, as main did it and as this branch does it.
    private static func readerCost(_ payloads: [Data], measureFrom: Int, main: inout [Double], head: inout [Double]) throws {
        let framer = MingaInboundFramer(maxPacketBytes: Int(UInt32.max))
        for (index, payload) in payloads.enumerated() {
            var framed = Data(capacity: payload.count + 4)
            withUnsafeBytes(of: UInt32(payload.count).bigEndian) { framed.append(contentsOf: $0) }
            framed.append(payload)
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            framed.withUnsafeBytes { framer.push($0) }
            guard case .packet(let bytes, let deliveries) = framer.next() else { preconditionFailure("packet did not frame") }
            let framedAt = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let decoded = try? decodeFrame(from: bytes)
            let decodedAt = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            withExtendedLifetime(deliveries) {}
            guard index >= measureFrom, let frame = decoded, frame.commands.contains(where: { if case .commitFrame = $0.command { true } else { false } }) else { continue }
            main.append(Double(decodedAt - framedAt) / 1_000)
            head.append(Double(decodedAt - start) / 1_000)
        }
    }

    @Test("reports the core's added reader-thread and main-thread cost per frame")
    func reportCost() throws {
        var lines: [String] = []
        for workload in try [Self.corpusWorkload()] + Self.captureWorkloads() {
            var readerMain: [Double] = []
            var readerHead: [Double] = []
            for _ in 0..<workload.rounds {
                for replay in workload.replays {
                    try Self.readerCost(replay, measureFrom: workload.measureFrom, main: &readerMain, head: &readerHead)
                }
            }
            // One unmeasured pass warms caches and the allocator in both modes.
            var warm = Samples()
            for replay in workload.replays {
                Self.replay(replay, measureFrom: workload.measureFrom, core: false, into: &warm)
                Self.replay(replay, measureFrom: workload.measureFrom, core: true, into: &warm)
            }
            var swiftOnly = Samples()
            var withCore = Samples()
            // Alternate the modes so machine drift lands on both.
            for round in 0..<workload.rounds {
                for replay in workload.replays {
                    if round.isMultiple(of: 2) {
                        Self.replay(replay, measureFrom: workload.measureFrom, core: false, into: &swiftOnly)
                        Self.replay(replay, measureFrom: workload.measureFrom, core: true, into: &withCore)
                    } else {
                        Self.replay(replay, measureFrom: workload.measureFrom, core: true, into: &withCore)
                        Self.replay(replay, measureFrom: workload.measureFrom, core: false, into: &swiftOnly)
                    }
                }
            }
            try #require(!swiftOnly.cpu.isEmpty && swiftOnly.cpu.count == withCore.cpu.count)
            try #require(!readerMain.isEmpty && readerMain.count == readerHead.count)
            lines.append(Self.line(workload.name, "reader-thread cpu", swift: readerMain, core: readerHead))
            lines.append(Self.line(workload.name, "main-thread cpu", swift: swiftOnly.cpu, core: withCore.cpu))
            lines.append(Self.line(workload.name, "main-thread wall", swift: swiftOnly.wall, core: withCore.wall))
        }
        guard Self.measuring else { return }
        let report = lines.joined(separator: "\n")
        print("CORE_SETTLE_COST\n\(report)")
        if let output = ProcessInfo.processInfo.environment["MINGA_CORE_SETTLE_BENCH_OUTPUT"] {
            try Data((report + "\n").utf8).write(to: URL(fileURLWithPath: output))
        }
    }
}
