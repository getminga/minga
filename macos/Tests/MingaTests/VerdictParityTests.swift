import Foundation
import MingaCore
import MingaProtocol
import MingaRustCore
import MingaUI
import Testing

/// Swift's content check and the shared Rust core's must agree on every frame they both judge. The core decides; a disagreement rejects the frame and is logged, so on real BEAM output there must be none.
@Suite("Frame verdict parity", .serialized)
@MainActor
struct VerdictParityTests {
    /// Every recorded BEAM packet in the corpus, in transcript order.
    private static func corpusPackets(_ entry: ConformanceIndexEntry) throws -> [Data] {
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

    private static func replay(_ packets: [Data]) -> (CoreFrameHarness, [FrameTransactionResult]) {
        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        for packet in packets {
            dispatcher.dispatch(harness.recorded(packet))
        }
        return (harness, results)
    }

    /// The structural dimensions both sides bound, as the core's framer and Swift's `FrameResourceWeight` name them.
    private static let structuralDimensions: [(name: String, core: WritableKeyPath<MingaStructuralWeight, Int>, swift: WritableKeyPath<FrameResourceWeight, Int>)] = [
        ("rows", \.rows, \.rows),
        ("spans", \.spans, \.spans),
        ("overlays", \.overlays, \.overlays),
        ("spliceEntries", \.spliceEntries, \.spliceEntries),
        ("locatorEntries", \.locatorEntries, \.locatorEntries),
    ]

    @Test("the framer's production transaction limits are Swift's staging limits and the advertised frame bytes")
    func productionLimitsMatchSwiftStaging() {
        let core = MingaTransactionLimits.production
        let staging = FrameResourcePolicy.default.staging.weight
        #expect(core.commands == staging.commands)
        #expect(core.stagedBytes == staging.ownedUTF8Bytes)
        #expect(core.wireBytes == Int(RESOURCE_MAX_FRAME_BYTES))
        for dimension in Self.structuralDimensions {
            #expect(core.structural[keyPath: dimension.core] == staging[keyPath: dimension.swift], "\(dimension.name)")
        }
    }

    /// The framer charges each structural dimension what Swift's decoder charges for the same bytes, so the same limit gives the same verdict.
    @Test("the core charges every corpus packet the structural weight Swift's decoder charges")
    func structuralWeightMatchesSwiftDecoder() throws {
        var exercised = Set<String>()
        var checked = 0
        for entry in conformanceSwiftEntries where entry.category != "pixels" {
            for packet in try Self.corpusPackets(entry) {
                guard let swift = try? decodeFrame(from: packet), let core = MingaStructuralWeight.of(payload: packet) else { continue }
                checked += 1
                for dimension in Self.structuralDimensions {
                    #expect(core[keyPath: dimension.core] == swift.resourceWeight[keyPath: dimension.swift], "\(entry.name) \(dimension.name)")
                    if core[keyPath: dimension.core] > 0 { exercised.insert(dimension.name) }
                }
            }
        }
        #expect(checked > 100)
        #expect(exercised == Set(Self.structuralDimensions.map(\.name)), "the corpus exercises \(exercised.sorted())")
    }

    /// A corpus keyframe that commits on its own, split so its commit arrives in a second packet: the framer holds the transaction open across the packet boundary.
    private static func splitKeyframe() throws -> (body: Data, commit: Data, weight: MingaStructuralWeight) {
        let commitSize = try #require({ if case .sized(let size) = commandSize([OP_COMMIT_FRAME] + [UInt8](repeating: 0, count: 64)) { size } else { nil } }())
        for entry in conformanceSwiftEntries where entry.category != "pixels" {
            for packet in try corpusPackets(entry) where packet.first == OP_BEGIN_FRAME && packet.count > commitSize {
                let split = packet.count - commitSize
                guard packet[packet.startIndex + split] == OP_COMMIT_FRAME,
                      let weight = MingaStructuralWeight.of(payload: packet), weight.rows > 0 else { continue }
                let (harness, _) = replay([packet])
                guard harness.statusOpcodes == [OP_FRAME_APPLIED] else { continue }
                return (Data(packet.prefix(split)), Data(packet.suffix(commitSize)), weight)
            }
        }
        Issue.record("no corpus keyframe with rows that applies on its own")
        throw CancellationError()
    }

    /// Settles a split keyframe with the core's framer held to `core` and Swift's staging to `swift`.
    private static func settleSplit(
        _ keyframe: (body: Data, commit: Data, weight: MingaStructuralWeight),
        core: MingaTransactionLimits, swift: FrameResourcePolicy
    ) -> (statuses: [UInt8], results: [FrameTransactionResult], disagreements: [String]) {
        let harness = CoreFrameHarness(limits: core)
        let dispatcher = harness.makeDispatcher(guiState: GUIState(), resourcePolicy: swift)
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.dispatch(harness.recorded(keyframe.body))
        dispatcher.dispatch(harness.recorded(keyframe.commit))
        return (harness.statusOpcodes, results, harness.core.disagreements.map(EditorCoreSession.disagreementMessage))
    }

    @Test("a transaction exactly at a structural limit is accepted by both validators, and one over it is refused by both, once")
    func structuralLimitParity() throws {
        let keyframe = try Self.splitKeyframe()
        var checked = 0
        for dimension in Self.structuralDimensions where keyframe.weight[keyPath: dimension.core] > 0 {
            let exact = keyframe.weight[keyPath: dimension.core]
            for (limit, applies) in [(exact, true), (exact - 1, false)] {
                var core = MingaTransactionLimits.production
                core.structural[keyPath: dimension.core] = limit
                var staging = FrameResourcePolicy.default.staging.weight
                staging[keyPath: dimension.swift] = limit
                let defaults = FrameResourcePolicy.default
                let policy = FrameResourcePolicy(wire: defaults.wire, decode: defaults.decode, staging: .init(weight: staging), resident: defaults.resident)

                // Each validator on its own, the other held to production limits, so neither verdict can come from the other.
                let coreAlone = Self.settleSplit(keyframe, core: core, swift: .default)
                let swiftAlone = Self.settleSplit(keyframe, core: .production, swift: policy)
                let both = Self.settleSplit(keyframe, core: core, swift: policy)

                let label = "\(dimension.name) limit \(limit) of \(exact)"
                let resourcePolicy = GeneratedProtocol.FrameRejectionReason.resourcePolicy.rawValue
                let terminal = GeneratedProtocol.FrameRejectionDisposition.terminalFrontendFailure.rawValue
                for (side, run) in [("core alone", coreAlone), ("Swift alone", swiftAlone), ("both", both)] {
                    #expect(run.disagreements.isEmpty, "\(label) \(side): \(run.disagreements)")
                    #expect(run.statuses == [applies ? OP_FRAME_APPLIED : OP_FRAME_REJECTED], "\(label) \(side)")
                    switch (applies, run.results.first, run.results.count) {
                    case (true, .applied?, 1):
                        break
                    case (false, .rejected(_, _, _, let reason, let disposition)?, 1):
                        #expect(reason == resourcePolicy && disposition == terminal, "\(label) \(side)")
                    default:
                        Issue.record("\(label) \(side): \(run.results)")
                    }
                }
            }
            checked += 1
        }
        #expect(checked >= 2)
    }

    @Test("the corpus produces no validator disagreement", arguments: conformanceSwiftEntries.filter { $0.category != "pixels" })
    func corpusAgrees(_ entry: ConformanceIndexEntry) throws {
        let (harness, results) = Self.replay(try Self.corpusPackets(entry))

        #expect(harness.core.disagreements.isEmpty, "\(entry.name): \(harness.core.disagreements.map(EditorCoreSession.disagreementMessage))")
        // The core answered every frame Swift's dispatcher reported, once.
        #expect(harness.statusOpcodes.count == results.count)
    }

    /// A frame cut short is rejected (or left open until the next begin_frame truncates it), and the stream recovers: the clean keyframe after it is judged the same by both validators, publishes, and gets exactly one frame_applied.
    @Test("after any truncation of a corpus frame, the next keyframe agrees and applies once")
    func truncationsRecover() throws {
        var checked = 0
        for entry in conformanceSwiftEntries where entry.category != "pixels" {
            for packet in try Self.corpusPackets(entry) where packet.first == OP_BEGIN_FRAME {
                let cuts = Set(stride(from: 1, to: packet.count, by: max(1, packet.count / 16)))
                for cut in cuts.sorted() {
                    let harness = CoreFrameHarness()
                    let dispatcher = harness.makeDispatcher(guiState: GUIState())
                    var results: [FrameTransactionResult] = []
                    dispatcher.onTransactionResult = { results.append($0) }
                    dispatcher.dispatch(harness.recorded(Data(packet.prefix(cut))))
                    let before = (statuses: harness.statusOpcodes.count, results: results.count)

                    // A new generation, so the keyframe is never older than anything the cut packet committed.
                    let recovery: UInt32 = 1_000_000
                    harness.send(CoreFrameHarness.keyframe(frameSeq: recovery, generation: recovery), to: dispatcher)

                    let context = "\(entry.name) cut at \(cut) of \(packet.count)"
                    #expect(harness.core.disagreements.isEmpty, "\(context): \(harness.core.disagreements.map(EditorCoreSession.disagreementMessage))")
                    #expect(harness.statusOpcodes.last == OP_FRAME_APPLIED, "\(context): \(harness.statusOpcodes)")
                    #expect(harness.statusOpcodes.dropFirst(before.statuses).filter { $0 == OP_FRAME_APPLIED }.count == 1, "\(context): \(harness.statusOpcodes)")
                    if case .applied(_, let frameSeq) = results.last { #expect(frameSeq == recovery, "\(context)") } else { Issue.record("\(context): the keyframe did not publish: \(results.dropFirst(before.results))") }
                    #expect(dispatcher.lastCommittedFrameSeq == recovery, "\(context)")
                    checked += 1
                }
            }
        }
        #expect(checked > 100)
    }

    /// The two decoders still differ on some malformed bytes the BEAM never sends (an extra trailing byte one accepts and the other refuses, for example). On such input the core must reject the frame, answer it once, and publish nothing.
    @Test("seeded byte flips in corpus frames never publish a frame the validators disagree on")
    func byteFlipsNeverPublishDisagreements() throws {
        // A fixed linear congruential sequence keeps every run identical.
        var state: UInt64 = 0x5EED_F00D
        func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
        var checked = 0
        var disputed = 0
        for entry in conformanceSwiftEntries where entry.category != "pixels" {
            for packet in try Self.corpusPackets(entry) where packet.first == OP_BEGIN_FRAME && packet.count > 13 {
                for _ in 0..<8 {
                    var mutated = packet
                    // Leave the begin_frame header alone so the frame keeps its identity.
                    let index = 13 + next(packet.count - 13)
                    mutated[mutated.startIndex + index] ^= UInt8(1 + next(255))
                    let (harness, results) = Self.replay([mutated])
                    if !harness.core.disagreements.isEmpty {
                        #expect(!results.contains { if case .applied = $0 { true } else { false } }, "\(entry.name) flip at \(index) published a disputed frame")
                        #expect(harness.statusOpcodes == [OP_FRAME_REJECTED], "\(entry.name) flip at \(index): \(harness.statusOpcodes)")
                        disputed += 1
                    }
                    checked += 1
                }
            }
        }
        #expect(checked > 0)
        #expect(disputed < checked)
    }
}
