import Darwin
import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI
import Testing

/// Measures what each frame costs, on the reader thread and on the main thread, with the shared Rust core settling every frame alone (#5957).
///
/// Reader thread: the core's framer reads each packet and decodes it into deliveries; Swift decodes nothing. Then the dispatcher's `FramePreparer` settles the deliveries ahead of time on a fork of the core and prepares each frame's publication (#5804). Both are timed per packet that settles a frame.
///
/// Main thread: each prepared packet is dispatched in a fresh dispatcher settling through `EditorCoreSession`: installing what the reader settled, assigning what it prepared, and writing the status. Framing and preparation happen on the reader thread in the app, so they are done before the timed dispatch. Run the same benchmark on another commit to compare the two.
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
        var prepare: [Double] = []
        var fallbacks = 0
        var preparedOnMain = 0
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
        return try ["scroll", "typing", "agent_stream", "chrome_heavy", "overview_cursor", "overview_publish"].compactMap { name in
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

    /// Replays one packet sequence through a fresh dispatcher and appends the cost of each measured packet that settles a frame, applied or rejected.
    private static func replay(_ payloads: [Data], measureFrom: Int, into samples: inout Samples) {
        let framer = RecordedPacketFramer()
        let packets = payloads.map { framer.packet($0) }
        let dispatcher = CommandDispatcher(
            cols: 220, rows: 60, guiState: GUIState(), frameAuthority: EditorCoreSession(), applicationEffectSink: { _ in }
        )
        var settled = 0
        dispatcher.onTransactionResult = { _ in settled += 1 }
        for (index, framed) in packets.enumerated() {
            let before = settled
            // The reader thread prepares each packet once the main thread has consumed the one before.
            let prepareStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            var packet: InboundPacket? = InboundPacket(
                deliveries: framed.deliveries, prepared: dispatcher.preparer.prepare(framed.deliveries), packetBytes: framed.packetBytes
            )
            let prepareEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let wallStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            // Released inside the timer, as the consume closure frees it on the main thread.
            Self.dispatchReleasing(&packet, to: dispatcher)
            let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let wallEnd = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard index >= measureFrom, settled != before else { continue }
            samples.cpu.append(Double(cpuEnd - cpuStart) / 1_000)
            samples.wall.append(Double(wallEnd - wallStart) / 1_000)
            samples.prepare.append(Double(prepareEnd - prepareStart) / 1_000)
        }
        samples.fallbacks += dispatcher.preparedFallbackCount
        samples.preparedOnMain += dispatcher.preparedOnMainCount
    }

    @inline(never)
    private static func dispatchReleasing(_ slot: inout InboundPacket?, to dispatcher: CommandDispatcher) {
        guard let packet = slot else { return }
        slot = nil
        dispatcher.dispatch(packet)
    }

    private static func percentile(_ sorted: [Double], _ ratio: Double) -> Double {
        sorted[min(max(Int((Double(sorted.count) * ratio).rounded(.up)) - 1, 0), sorted.count - 1)]
    }

    private static func summary(_ values: [Double]) -> (p50: Double, p95: Double, max: Double) {
        let sorted = values.sorted()
        return (percentile(sorted, 0.50), percentile(sorted, 0.95), sorted.last ?? 0)
    }

    private static func line(_ workload: String, _ clock: String, _ values: [Double]) -> String {
        let s = summary(values)
        return "\(workload) \(clock) frames=\(values.count) " + String(format: "p50 %.1f us | p95 %.1f us | max %.1f us", s.p50, s.p95, s.max)
    }

    /// Times the reader thread's work for each packet that settles a frame: the core's framer reading it into deliveries.
    private static func readerCost(_ payloads: [Data], measureFrom: Int, into samples: inout [Double]) {
        let framer = MingaInboundFramer(maxPacketBytes: Int(UInt32.max))
        var session = MingaCoreSession()
        for (index, payload) in payloads.enumerated() {
            var framed = Data(capacity: payload.count + 4)
            withUnsafeBytes(of: UInt32(payload.count).bigEndian) { framed.append(contentsOf: $0) }
            framed.append(payload)
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            framed.withUnsafeBytes { framer.push($0) }
            guard case .packet(_, let deliveries) = framer.next() else { preconditionFailure("packet did not frame") }
            let framedAt = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            // The packet settles a frame when the core, settling the deliveries untimed, reports a settlement for it.
            session.receive(deliveries)
            var settles = false
            while true {
                let step = session.settleStep()
                if step == .exhausted { break }
                if case .settled = step { settles = true }
            }
            while session.takeOutbound() != nil {}
            _ = session.drainEffects()
            guard index >= measureFrom, settles else { continue }
            samples.append(Double(framedAt - start) / 1_000)
        }
    }

    @Test("reports the reader-thread and main-thread cost per frame")
    func reportCost() throws {
        var lines: [String] = []
        for workload in try [Self.corpusWorkload()] + Self.captureWorkloads() {
            var reader: [Double] = []
            for _ in 0..<workload.rounds {
                for replay in workload.replays {
                    Self.readerCost(replay, measureFrom: workload.measureFrom, into: &reader)
                }
            }
            // One unmeasured pass warms caches and the allocator.
            var warm = Samples()
            for replay in workload.replays {
                Self.replay(replay, measureFrom: workload.measureFrom, into: &warm)
            }
            var main = Samples()
            for _ in 0..<workload.rounds {
                for replay in workload.replays {
                    Self.replay(replay, measureFrom: workload.measureFrom, into: &main)
                }
            }
            try #require(!main.cpu.isEmpty && !reader.isEmpty)
            lines.append(Self.line(workload.name, "reader-thread cpu", reader))
            lines.append(Self.line(workload.name, "reader-thread prepare cpu", main.prepare))
            lines.append(Self.line(workload.name, "main-thread cpu", main.cpu))
            lines.append(Self.line(workload.name, "main-thread wall", main.wall))
            lines.append("\(workload.name) prepared-fallbacks \(main.fallbacks) prepared-on-main \(main.preparedOnMain)")
            #expect(main.fallbacks == 0, "every prepared packet installs")
            #expect(main.preparedOnMain == 0, "the replay prepares every packet off the timed dispatch")
        }
        guard Self.measuring else { return }
        let report = lines.joined(separator: "\n")
        print("CORE_SETTLE_COST\n\(report)")
        if let output = ProcessInfo.processInfo.environment["MINGA_CORE_SETTLE_BENCH_OUTPUT"] {
            try Data((report + "\n").utf8).write(to: URL(fileURLWithPath: output))
        }
    }
}
