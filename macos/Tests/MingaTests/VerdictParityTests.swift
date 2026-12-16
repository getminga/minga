import Foundation
import MingaCore
import MingaProtocol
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
