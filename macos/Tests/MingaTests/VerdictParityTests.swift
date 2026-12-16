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
    /// rust/reference/src/gutter.rs: a gutter chunk (0x05, 0x07, 0x08, 0x0B, 0x0C) adds its entries and any other section takes its last copy, in any order. Both validators read a repeated gutter that way, so production staging and the core commit the same frames.
    @Test("a gutter that sends every section twice, and one that sends overview marks before their header, commit through Swift's staging and the core alike")
    func repeatedGutterSectionsCommitOnBothSides() throws {
        func u16(_ value: UInt16, _ data: inout Data) { CoreFrameHarness.appendU16(value, to: &data) }
        func u32(_ value: UInt32, _ data: inout Data) { CoreFrameHarness.appendU32(value, to: &data) }
        func u64(_ value: UInt64, _ data: inout Data) { CoreFrameHarness.appendU64(value, to: &data) }
        func gutter(_ sections: [(UInt8, Data)]) -> Data {
            var out = Data([OP_GUI_GUTTER, UInt8(sections.count)])
            for (id, body) in sections {
                out.append(id)
                u16(UInt16(body.count), &out)
                out.append(body)
            }
            return out
        }
        func window(row: UInt16) -> Data {
            var body = Data()
            for value: UInt16 in [1, row, 0, 24] { u16(value, &body) }
            body.append(1)
            u16(80, &body)
            return body
        }
        func config(cursorLine: UInt32) -> Data {
            var body = Data()
            u32(cursorLine, &body)
            body.append(contentsOf: [0, 4, 2])
            return body
        }
        func resident(epoch: UInt32, lineCount: UInt32, retain: UInt8) -> Data {
            var body = Data()
            u32(epoch, &body)
            u32(lineCount, &body)
            body.append(retain)
            return body
        }
        func overrides(line: UInt32) -> Data {
            var body = Data()
            u16(1, &body)
            u32(line, &body)
            body.append(contentsOf: [0, 1])
            u32(0xFFFF_FFFF, &body)
            return body
        }
        func authorship(kind: UInt8, base: UInt64, revision: UInt64) -> Data {
            var body = Data([kind])
            u64(base, &body)
            u64(revision, &body)
            return body
        }
        typealias Region = (role: UInt8, unit: UInt64, firstLine: UInt32, lastLine: UInt32)
        func regions(_ list: [Region]) -> Data {
            var body = Data()
            u16(UInt16(list.count), &body)
            for region in list {
                body.append(region.role)
                u64(region.unit, &body)
                u32(region.firstLine, &body)
                u32(0, &body)
                u32(region.lastLine, &body)
            }
            return body
        }
        func text16(_ text: String) -> Data {
            var body = Data()
            let bytes = Data(text.utf8)
            u16(UInt16(bytes.count), &body)
            body.append(bytes)
            return body
        }
        func overview(revision: UInt64, retain: UInt8) -> Data {
            var body = Data()
            u64(revision, &body)
            body.append(retain)
            return body
        }
        func marks(line: UInt32) -> Data {
            var body = Data()
            u16(1, &body)
            u32(line, &body)
            body.append(0)
            return body
        }
        func review(rowID: UInt64) -> Data {
            var body = Data()
            u16(1, &body)
            u64(rowID, &body)
            body.append(2)
            return body
        }
        func labels(unit: UInt64, _ text: String) -> Data {
            var body = Data()
            u16(1, &body)
            u64(unit, &body)
            body.append(text16(text))
            return body
        }
        func frame(_ seq: UInt32, base: UInt32, _ content: Data) -> Data {
            var payload = CoreFrameHarness.wire(.beginFrame(frameSeq: seq, baseFrameSeq: base, generation: 1))
            if base == 0 { payload.append(CoreFrameHarness.wire(.guiTheme(slots: CoreFrameHarness.completeTheme()))) }
            payload.append(content)
            payload.append(CoreFrameHarness.wire(.commitFrame(frameSeq: seq, seq: 0)))
            return payload
        }

        let harness = CoreFrameHarness()
        let dispatcher = harness.makeDispatcher(guiState: GUIState())
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        // Rows 1 to 12 hold lines 0 to 11, so the review marks name rows the window has.
        let first: Region = (0, 42, 2, 5)
        let second: Region = (4, 0, 8, 9)
        dispatcher.dispatch(harness.recorded(frame(1, base: 0,
            CoreFrameHarness.residentWindowContent(windowID: 1, epoch: 9, lineCount: 12) + gutter([
                (0x01, window(row: 0)), (0x02, config(cursorLine: 0)), (0x04, resident(epoch: 9, lineCount: 12, retain: 0)),
                (0x05, overrides(line: 0)), (0x06, authorship(kind: 0, base: 0, revision: 10)), (0x07, regions([first, second])),
            ]))))

        // every_section_twice's layout, without dense entries (0x03), which a gutter cannot carry with resident ones. The
        // first copies would not stand alone: a pane origin the window's geometry does not have, another epoch and line
        // count, an overview retaining a revision nothing committed, a label for a unit the frame drops.
        let added: [Region] = [(0, 77, 0, 0), (0, 78, 6, 6)]
        func copy(_ n: Int) -> [(UInt8, Data)] {
            [
                (0x01, window(row: n == 1 ? 7 : 0)),
                (0x02, config(cursorLine: UInt32(n))),
                (0x04, n == 1 ? resident(epoch: 5, lineCount: 3, retain: 0) : resident(epoch: 9, lineCount: 12, retain: 0)),
                (0x05, overrides(line: UInt32(n + 2))),
                (0x06, authorship(kind: 2, base: 10, revision: UInt64(10 + n))),
                (0x07, regions([added[n - 1]])),
                (0x08, regions([n == 1 ? first : second])),
                (0x09, text16("message \(n)")),
                (0x0A, overview(revision: UInt64(40 + n), retain: n == 1 ? 1 : 0)),
                (0x0B, marks(line: UInt32(4 + n))),
                (0x0C, review(rowID: UInt64(2 + n))),
                (0x0D, n == 1 ? labels(unit: 42, "label 1") : labels(unit: 78, "label 2")),
            ]
        }
        dispatcher.dispatch(harness.recorded(frame(2, base: 1, gutter(copy(1) + copy(2)))))

        // Overview marks before their header.
        dispatcher.dispatch(harness.recorded(frame(3, base: 2, gutter([
            (0x01, window(row: 0)), (0x02, config(cursorLine: 0)), (0x04, resident(epoch: 9, lineCount: 12, retain: 1)),
            (0x06, authorship(kind: 1, base: 12, revision: 12)), (0x0B, marks(line: 3)), (0x0A, overview(revision: 43, retain: 0)),
        ]))))

        #expect(results == [.applied(generation: 1, frameSeq: 1), .applied(generation: 1, frameSeq: 2), .applied(generation: 1, frameSeq: 3)])
        #expect(harness.core.disagreements.isEmpty, "\(harness.core.disagreements.map(EditorCoreSession.disagreementMessage))")
        #expect(dispatcher.lastCommittedFrameSeq == 3)
        let surface = try #require(dispatcher.committedEditorSnapshot?.surface(for: 1))
        #expect(surface.authorship?.revision == 12)
        #expect(surface.authorship?.unitLabel(for: 78) == "label 2" && surface.authorship?.unitLabel(for: 42) == nil)
    }
}
