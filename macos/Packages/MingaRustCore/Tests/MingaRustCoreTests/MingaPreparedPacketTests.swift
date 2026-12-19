import Foundation
import MingaRustCore
import Testing

/// Settling a packet ahead of time on a fork, on the reader thread, and installing its steps into the session on the main thread (#5804), across the Swift FFI.
@Suite("Prepared packets")
struct MingaPreparedPacketTests {
    private typealias Wire = CoreCommittedStateTests

    private static func packet4(_ payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var framed = Data(bytes: &length, count: 4)
        framed.append(payload)
        return framed
    }

    private static func keyframe(_ frameSeq: UInt32) -> Data {
        Wire.beginFrameCmd(frameSeq: frameSeq, baseFrameSeq: 0, generation: 1)
            + Wire.prebuiltFullThemeCmd
            + Wire.commitFrameCmd(frameSeq: frameSeq, inputSeq: 0)
    }

    private static func delta(_ frameSeq: UInt32, base: UInt32) -> Data {
        Wire.beginFrameCmd(frameSeq: frameSeq, baseFrameSeq: base, generation: 1)
            + Wire.commitFrameCmd(frameSeq: frameSeq, inputSeq: frameSeq)
    }

    private static func deliveries(_ payload: Data, framer: MingaInboundFramer) throws -> MingaInboundDeliveries {
        Self.packet4(payload).withUnsafeBytes { framer.push($0) }
        guard case .packet(_, let deliveries) = framer.next() else { throw CocoaError(.fileReadCorruptFile) }
        return deliveries
    }

    @Test("a packet prepared on a fork installs as the session would have settled it, and commits nothing until it does")
    func preparedPacketInstallsAsSettled() throws {
        let payloads = [Self.keyframe(1), Self.delta(2, base: 1) + Self.delta(3, base: 2)]
        var ordinary = MingaCoreSession()
        let ordinaryFramer = MingaInboundFramer(maxPacketBytes: 1 << 20)
        var installed = MingaCoreSession()
        let preparedFramer = MingaInboundFramer(maxPacketBytes: 1 << 20)
        var fork = installed.fork()
        for payload in payloads {
            ordinary.receive(try Self.deliveries(payload, framer: ordinaryFramer))
            var settled: [MingaSettleStep] = []
            while case let step = ordinary.settleStep(), step != .exhausted { settled.append(step) }
            let statuses = ordinary.drainOutbound()

            let revision = installed.revision
            let packet = fork.prepare(try Self.deliveries(payload, framer: preparedFramer))
            #expect(installed.revision == revision, "preparing commits nothing")
            #expect(packet.steps.map(\.step) == settled)
            for index in packet.steps.indices {
                let accepted = installed.install(packet, step: index)
                #expect(accepted)
            }
            #expect(packet.steps.flatMap(\.statuses) == statuses)
            #expect(installed.revision == ordinary.revision)
            #expect(installed.frameIdentity == ordinary.frameIdentity)
            #expect(installed.token == packet.resultFork.token)
            fork = packet.resultFork
        }
        #expect(installed.frameIdentity == MingaFrameIdentity(generation: 1, frameSeq: 3))
    }

    @Test("a step prepared on another state is refused, and its delivery settles the ordinary way")
    func stalePreparedStepIsRefused() throws {
        var session = MingaCoreSession()
        let framer = MingaInboundFramer(maxPacketBytes: 1 << 20)
        session.receive(try Self.deliveries(Self.keyframe(1), framer: framer))
        while session.settleStep() != .exhausted {}
        _ = session.drainOutbound()

        let stale = session.fork()
        session.receive(try Self.deliveries(Self.delta(2, base: 1), framer: framer))
        while session.settleStep() != .exhausted {}
        _ = session.drainOutbound()
        #expect(session.token != stale.token)

        let packet = stale.prepare(try Self.deliveries(Self.delta(3, base: 2), framer: framer))
        let revision = session.revision
        let accepted = session.install(packet, step: 0)
        #expect(!accepted)
        #expect(session.revision == revision, "a refused step changes nothing")
        session.receive(packet, from: 0)
        guard case .settled(let settlement) = session.settleStep() else {
            Issue.record("the refused delivery did not settle"); return
        }
        #expect(settlement.status == .applied)
        #expect(session.frameIdentity == MingaFrameIdentity(generation: 1, frameSeq: 3))
    }
}
