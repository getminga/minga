import Foundation
import MingaProtocol
import MingaRustCore
import Testing

/// The reader-thread framer and the session's settlement, across the Swift FFI.
@Suite("Inbound framer and settlement")
struct MingaInboundFramerTests {
    private typealias Wire = SwiftRustDifferentialTests

    private static func packet4(_ payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var framed = Data(bytes: &length, count: 4)
        framed.append(payload)
        return framed
    }

    private static func keyframe(_ frameSeq: UInt32, generation: UInt32 = 1) -> Data {
        Wire.beginFrameCmd(frameSeq: frameSeq, baseFrameSeq: 0, generation: generation)
            + Wire.prebuiltFullThemeCmd
            + Wire.commitFrameCmd(frameSeq: frameSeq, inputSeq: 0)
    }

    private static func push(_ data: Data, into framer: MingaInboundFramer) {
        data.withUnsafeBytes { framer.push($0) }
    }

    @Test("a packet split across reads frames once, with its length and deliveries")
    func splitPacketFramesOnce() throws {
        let framer = MingaInboundFramer(maxPacketBytes: 1 << 20)
        let payload = Self.keyframe(1)
        let stream = Self.packet4(payload)

        Self.push(stream.prefix(3), into: framer)
        guard case .needMore = framer.next() else { Issue.record("a partial prefix framed"); return }
        Self.push(stream.dropFirst(3).prefix(10), into: framer)
        guard case .needMore = framer.next() else { Issue.record("a partial payload framed"); return }
        Self.push(stream.dropFirst(13), into: framer)
        guard case .packet(let framed, let deliveries) = framer.next() else {
            Issue.record("the complete packet did not frame"); return
        }
        #expect(framed == payload.count)
        guard case .needMore = framer.next() else { Issue.record("one packet framed twice"); return }

        var session = MingaCoreSession()
        session.receive(deliveries)
        guard case .settled(let settlement) = session.settleStep() else {
            Issue.record("the frame did not settle"); return
        }
        #expect(settlement.status == .applied)
        #expect(settlement.frameSeq == 1)
        #expect(session.frameIdentity == MingaFrameIdentity(generation: 1, frameSeq: 1))
        #expect(session.takeOutbound() != nil)
        #expect(session.takeOutbound() == nil)
        #expect(session.settleStep() == .exhausted)
    }

    @Test("an over-limit length prefix is refused before its payload")
    func overLimitPrefixIsRefused() {
        let framer = MingaInboundFramer(maxPacketBytes: 8)
        Self.push(Data([0, 0, 0, 9]), into: framer)
        guard case .tooLarge(let declared) = framer.next() else { Issue.record("over-limit packet accepted"); return }
        #expect(declared == 9)
    }

    @Test("the core alone refuses a frame it cannot hold, answers it once, and reports the commit's input_seq")
    func coreRefusalRejects() throws {
        let framer = MingaInboundFramer(maxPacketBytes: 1 << 20)
        // A keyframe with no theme: the core's own validation refuses it, with no verdict from Swift.
        let themeless = Wire.beginFrameCmd(frameSeq: 1, baseFrameSeq: 0, generation: 1)
            + Wire.commitFrameCmd(frameSeq: 1, inputSeq: 9)
        Self.push(Self.packet4(themeless), into: framer)
        guard case .packet(_, let deliveries) = framer.next() else { Issue.record("no packet"); return }
        var session = MingaCoreSession()
        session.receive(deliveries)
        guard case .settled(let settlement) = session.settleStep() else {
            Issue.record("the frame did not settle"); return
        }
        #expect(settlement.status == .rejected(
            reason: GeneratedProtocol.FrameRejectionReason.missingTheme.rawValue,
            disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
        ))
        #expect(settlement.inputSeq == 9)
        #expect(session.frameIdentity == nil)
        #expect(session.takeOutbound() != nil)
        #expect(session.takeOutbound() == nil)
    }

    @Test("out-of-band effects settle with no status, and a replaced connection forgets the committed frame")
    func outOfBandAndReplacement() throws {
        let framer = MingaInboundFramer(maxPacketBytes: 1 << 20)
        let title = Wire.len16Command(OP_SET_TITLE, Data("t".utf8))
        Self.push(Self.packet4(title + Self.keyframe(1)), into: framer)
        guard case .packet(_, let deliveries) = framer.next() else { Issue.record("no packet"); return }
        var session = MingaCoreSession()
        session.receive(deliveries)

        #expect(session.settleStep() == .outOfBand)
        #expect(session.drainEffects() == [.title("t")])
        #expect(session.takeOutbound() == nil)
        guard case .settled(let settlement) = session.settleStep() else {
            Issue.record("the frame did not settle"); return
        }
        #expect(settlement.status == .applied)

        session.replaceConnection()
        #expect(session.frameIdentity == nil)
        #expect(session.takeOutbound() == nil)
    }
}
