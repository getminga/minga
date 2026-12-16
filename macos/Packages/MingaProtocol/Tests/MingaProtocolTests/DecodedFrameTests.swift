import Foundation
import MingaProtocol
import Testing

@Suite("Transactional frame decoding")
struct DecodedFrameTests {
    @Test("later truncation publishes no partial commands")
    func atomicFailure() {
        var packet = Data([OP_SET_WINDOW_BG, 1, 2, 3, OP_SET_TITLE, 0, 4])
        packet.append(contentsOf: [0x61, 0x62])
        var published: [RenderCommand] = []

        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommands(from: packet) { published.append($0) }
        }
        #expect(published.isEmpty)
    }

    @Test("nested string lengths cannot consume the following command")
    func nestedLengthIsSectionBounded() {
        var packet = Data([OP_GUI_STATUS_BAR, 1, 0x03, 0, 10])
        packet.append(Data(repeating: 0, count: 8))
        packet.append(contentsOf: [0, 4]) // hint length exceeds this section
        packet.append(contentsOf: [OP_SET_WINDOW_BG, 1, 2, 3])
        var published: [RenderCommand] = []

        #expect(throws: ProtocolDecodeError.self) {
            try decodeCommands(from: packet) { published.append($0) }
        }
        #expect(published.isEmpty)
    }

    @Test("unknown size-framed commands fail closed")
    func unknownSizedCommand() {
        let packet = Data([0xFE, 0, 2, 0xAA, 0xBB])
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeFrame(from: packet)
        }
    }

    @Test("shell effects are validated but left out of the frame the app stages")
    func shellEffectsComeOnlyFromTheCore() throws {
        let packet = Data([
            OP_SET_TITLE, 0, 1, 0x61,
            OP_SET_WINDOW_BG, 1, 2, 3,
            OP_SET_CURSOR_SHAPE, CURSOR_BLOCK,
        ])
        let frame = try decodeFrame(from: packet)

        #expect(frame.commands.map(\.opcode) == [OP_SET_CURSOR_SHAPE])
        #expect(frame.resourceWeight.commands == 3)
        #expect(throws: ProtocolDecodeError.self) {
            _ = try decodeFrame(from: Data([OP_SET_TITLE, 0, 9, 0x61]))
        }
    }

    @Test("metrics expose zero tail copies and one frame allocation")
    func metrics() throws {
        let packet = Data([OP_SET_WINDOW_BG, 1, 2, 3, OP_COMMIT_FRAME, 0, 0, 0, 1, 0, 0, 0, 2])
        let frame = try decodeFrame(from: packet, collectOwnedMetrics: true, includeCoreShellEffects: true)

        #expect(frame.commands.count == 2)
        #expect(frame.metrics.packetBytes == packet.count)
        #expect(frame.metrics.bytesCopied == 0)
        #expect(frame.metrics.allocations == 1)
        #expect(frame.metrics.actorHopCount == 0)
        #expect(frame.recordingActorHop().metrics.actorHopCount == 1)
        #expect(frame.metrics.decodeDuration >= .zero)
    }

    @Test("resource usage freezes into the decoded frame")
    func frozenResourceUsage() throws {
        let packet = Data([OP_SET_TITLE, 0, 3, 0x61, 0x62, 0x63])
        let frame = try decodeFrame(from: packet, includeCoreShellEffects: true)

        #expect(frame.resourceWeight.commands == 1)
        #expect(frame.resourceWeight.ownedUTF8Bytes == 3)
        #expect(frame.resourceWeight.arrayEntries == 1)
    }

    @Test("array reservation rejects before payload-proportional allocation")
    func arrayPreallocationLimit() {
        let packet = Data([
            OP_GUI_THEME, 3,
            1, 1, 2, 3,
            2, 4, 5, 6,
            3, 7, 8, 9
        ])
        let defaults = FrameResourcePolicy.default
        let policy = FrameResourcePolicy(
            wire: defaults.wire,
            decode: .init(weight: .init(
                commands: 1, ownedUTF8Bytes: 64, arrayEntries: 2,
                rows: 0, spans: 0, overlays: 0, spliceEntries: 0, locatorEntries: 0
            )),
            staging: defaults.staging,
            resident: defaults.resident
        )

        do {
            _ = try decodeFrame(from: packet, policy: policy)
            Issue.record("expected array-entry resource rejection")
        } catch let error as ProtocolDecodeError {
            #expect(error.isResourceFailure)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test("generated picker strings and both item arrays reserve before materialization")
    func generatedPickerReservations() throws {
        let items = Data([
            0, 1,
            0, 0, 0, 0,
            0, 1, 0x61,
            0, 1, 0x62,
            0, 1, 0x63,
            1, 0, 2,
            0, 0, 0, 1,
            0, 0, 0,
            0, 0,
            0, 0
        ])
        var packet = Data([OP_GUI_PICKER, 1, 0x03, 0, 0, 0, UInt8(items.count)])
        packet.append(items)
        let defaults = FrameResourcePolicy.default
        let constrained = FrameResourcePolicy(
            wire: defaults.wire,
            decode: .init(weight: .init(
                commands: 1, ownedUTF8Bytes: 3, arrayEntries: 2,
                rows: 0, spans: 0, overlays: 0, spliceEntries: 0, locatorEntries: 0
            )),
            staging: defaults.staging,
            resident: defaults.resident
        )

        do {
            _ = try decodeFrame(from: packet, policy: constrained)
            Issue.record("expected mapped picker array reservation to exceed the limit")
        } catch let error as ProtocolDecodeError {
            #expect(error.isResourceFailure)
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let frame = try decodeFrame(from: packet)
        #expect(frame.resourceWeight.ownedUTF8Bytes == 3)
        #expect(frame.resourceWeight.arrayEntries == 4)
    }

    @Test("reservation probe runs before array materialization")
    func reservationProbeOrder() throws {
        let packet = Data([
            OP_GUI_THEME, 2,
            1, 1, 2, 3,
            2, 4, 5, 6
        ])
        let capture = ReservationCapture()
        _ = try decodeFrame(from: packet, reservationProbe: { dimension, resulting in
            capture.record(dimension, resulting: resulting)
        })

        #expect(capture.snapshot().contains(.arrayEntries, resulting: 2))
    }

    @Test("resource arithmetic rejects overflow without trapping")
    func checkedWeightOverflow() {
        let nearMaximum = FrameResourceWeight(ownedUTF8Bytes: .max)
        #expect(throws: FrameResourceError.arithmeticOverflow) {
            _ = try nearMaximum.adding(FrameResourceWeight(ownedUTF8Bytes: 1))
        }
    }

    @Test("correlated resource failure retains the leading frame envelope")
    func correlatedFailureEnvelope() {
        var packet = Data([OP_BEGIN_FRAME, 0, 0, 0, 7, 0, 0, 0, 3, 0, 0, 0, 9])
        packet.append(contentsOf: [OP_SET_TITLE, 0, 2, 0x61, 0x62])
        let defaults = FrameResourcePolicy.default
        let policy = FrameResourcePolicy(
            wire: defaults.wire,
            decode: .init(weight: .init(
                commands: 2, ownedUTF8Bytes: 1, arrayEntries: 0,
                rows: 0, spans: 0, overlays: 0, spliceEntries: 0, locatorEntries: 0
            )),
            staging: defaults.staging,
            resident: defaults.resident
        )

        do {
            _ = try decodeFrame(from: packet, policy: policy)
            Issue.record("expected correlated resource rejection")
        } catch let error as ProtocolDecodeError {
            #expect(error.isResourceFailure)
            #expect(error.frameEnvelope == FrameEnvelope(
                generation: 9, frameSeq: 7, baseFrameSeq: 3
            ))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test("valid begin followed by an unknown opcode retains its envelope")
    func unknownOpcodeRetainsEnvelope() {
        let envelope = FrameEnvelope(generation: 9, frameSeq: 7, baseFrameSeq: 3)
        var packet = beginFramePacket(envelope)
        packet.append(0xFF)

        assertFailureEnvelope(packet, equals: envelope)
    }

    @Test("truncated payload after a valid begin retains its envelope")
    func truncatedPayloadRetainsEnvelope() {
        let envelope = FrameEnvelope(generation: 9, frameSeq: 7, baseFrameSeq: 3)
        var packet = beginFramePacket(envelope)
        packet.append(contentsOf: [OP_SET_TITLE, 0, 2, 0x61])

        assertFailureEnvelope(packet, equals: envelope)
    }

    @Test("malformed commit after a valid begin retains its envelope")
    func malformedCommitRetainsEnvelope() {
        let envelope = FrameEnvelope(generation: 9, frameSeq: 7, baseFrameSeq: 3)
        var packet = beginFramePacket(envelope)
        packet.append(contentsOf: [OP_COMMIT_FRAME, 0, 0, 0, 7])

        assertFailureEnvelope(packet, equals: envelope)
    }

    @Test("production decode skips deep owned-value accounting")
    func productionMetricsStayLightweight() throws {
        let packet = makeRenderingPacket(size: 64 * 1024)
        let frame = try decodeFrame(from: packet)

        #expect(frame.metrics.bytesCopied == -1)
        #expect(frame.metrics.allocations == -1)
    }

    @Test("deterministic copy scaling seam covers 64 KiB through 64 MiB")
    func releaseScalingSeam() throws {
        let sizes = [64 * 1024, 1024 * 1024, 16 * 1024 * 1024, 64 * 1024 * 1024]

        for packetSize in sizes {
            let packet = makeRenderingPacket(size: packetSize)
            let frame = try decodeFrame(from: packet, collectOwnedMetrics: true, includeCoreShellEffects: true)

            #expect(frame.metrics.packetBytes == packetSize)
            #expect(frame.metrics.bytesCopied == packetSize - frame.commands.count * 3)
            #expect(frame.metrics.allocations == frame.commands.count + 1)
        }
    }

    private func makeRenderingPacket(size: Int) -> Data {
        var packet = Data(capacity: size)
        var remaining = size
        while remaining > 65_538 {
            let commandSize = remaining - 65_538 == 1 ? 65_537 : 65_538
            let textSize = commandSize - 3
            packet.append(OP_SET_TITLE)
            packet.append(UInt8((textSize >> 8) & 0xFF))
            packet.append(UInt8(textSize & 0xFF))
            packet.append(Data(repeating: 0x61, count: textSize))
            remaining -= commandSize
        }
        if remaining == 2 {
            packet.append(contentsOf: [OP_SET_CURSOR_SHAPE, CURSOR_BLOCK])
        } else if remaining >= 3 {
            let textSize = remaining - 3
            packet.append(OP_SET_TITLE)
            packet.append(UInt8((textSize >> 8) & 0xFF))
            packet.append(UInt8(textSize & 0xFF))
            packet.append(Data(repeating: 0x61, count: textSize))
        }
        return packet
    }

    private func beginFramePacket(_ envelope: FrameEnvelope) -> Data {
        Data([
            OP_BEGIN_FRAME,
            UInt8((envelope.frameSeq >> 24) & 0xFF),
            UInt8((envelope.frameSeq >> 16) & 0xFF),
            UInt8((envelope.frameSeq >> 8) & 0xFF),
            UInt8(envelope.frameSeq & 0xFF),
            UInt8((envelope.baseFrameSeq >> 24) & 0xFF),
            UInt8((envelope.baseFrameSeq >> 16) & 0xFF),
            UInt8((envelope.baseFrameSeq >> 8) & 0xFF),
            UInt8(envelope.baseFrameSeq & 0xFF),
            UInt8((envelope.generation >> 24) & 0xFF),
            UInt8((envelope.generation >> 16) & 0xFF),
            UInt8((envelope.generation >> 8) & 0xFF),
            UInt8(envelope.generation & 0xFF),
        ])
    }

    private func assertFailureEnvelope(_ packet: Data, equals envelope: FrameEnvelope) {
        do {
            _ = try decodeFrame(from: packet)
            Issue.record("expected packet decode failure")
        } catch let error as ProtocolDecodeError {
            #expect(error.frameEnvelope == envelope)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}

private final class ReservationCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(FrameResourceDimension, Int)] = []

    func record(_ dimension: FrameResourceDimension, resulting: Int) {
        lock.lock()
        values.append((dimension, resulting))
        lock.unlock()
    }

    func snapshot() -> ReservationSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return ReservationSnapshot(values: values)
    }
}

private struct ReservationSnapshot {
    let values: [(FrameResourceDimension, Int)]

    func contains(_ dimension: FrameResourceDimension, resulting: Int) -> Bool {
        values.contains { $0.0 == dimension && $0.1 == resulting }
    }
}
