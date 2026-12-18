import MingaCore
import Foundation
import MingaProtocol
import Testing

@Suite("Operation receipt protocol")
struct OperationProtocolTests {
    @Test("encodes attempted and last-visible evidence in fixed layout")
    func encodeNativeResult() {
        let pipe = Pipe()
        let encoder = try! ProtocolEncoder(output: pipe.fileHandleForWriting)
        let evidence = MingaProtocol.NativePresentationEvidence(targetToken: 72, applicationRevision: 44, generation: 3, frameSeq: 10, windowID: 4, focusReady: true, boundary: .metalDrawableCompleted)
        let lastVisible = MingaProtocol.NativePresentationEvidence(targetToken: 61, applicationRevision: 43, generation: 2, frameSeq: 9, windowID: 1, focusReady: true, boundary: .metalDrawableCompleted)

        encoder.send(.operationNativeResult(MingaProtocol.NativeOperationResult(operationID: 71, targetToken: 72, outcome: .ready, evidence: evidence, lastVisible: lastVisible)))
        #expect(encoder.waitForPendingWritesForTesting())
        pipe.fileHandleForWriting.closeFile()
        let framed = pipe.fileHandleForReading.readDataToEndOfFile()
        let payload = framed.subdata(in: 4..<framed.count)

        #expect(payload.count == 57)
        #expect(payload[0] == OP_OPERATION_NATIVE_RESULT)
        #expect(readU64(payload, 1) == 71)
        #expect(readU64(payload, 9) == 72)
        #expect(readU32(payload, 17) == 3)
        #expect(readU32(payload, 21) == 10)
        #expect(readU16(payload, 25) == 4)
        #expect(payload[27] == NativeOperationResult.Outcome.ready.rawValue)
        #expect(payload[28] == 1)
        #expect(payload[29] == NativePresentationEvidence.Boundary.metalDrawableCompleted.rawValue)
        #expect(readU32(payload, 30) == 44)
        #expect(readU64(payload, 34) == 61)
        #expect(readU32(payload, 42) == 2)
        #expect(readU32(payload, 46) == 9)
        #expect(readU16(payload, 50) == 1)
        #expect(payload[52] == 1)
        #expect(readU32(payload, 53) == 43)
    }

    @Test("encodes continuous native presentation evidence in fixed layout")
    func encodeNativePresentationObservation() {
        let pipe = Pipe()
        let encoder = try! ProtocolEncoder(output: pipe.fileHandleForWriting)
        let evidence = MingaProtocol.NativePresentationEvidence(targetToken: 72, applicationRevision: 44, generation: 3, frameSeq: 10, windowID: 4, focusReady: true, boundary: .metalDrawableCompleted)

        encoder.send(.nativePresentationObservation(evidence))
        #expect(encoder.waitForPendingWritesForTesting())
        pipe.fileHandleForWriting.closeFile()
        let framed = pipe.fileHandleForReading.readDataToEndOfFile()
        let payload = framed.subdata(in: 4..<framed.count)

        #expect(payload.count == 24)
        #expect(payload[0] == OP_NATIVE_PRESENTATION_OBSERVATION)
        #expect(readU64(payload, 1) == 72)
        #expect(readU32(payload, 9) == 44)
        #expect(readU32(payload, 13) == 3)
        #expect(readU32(payload, 17) == 10)
        #expect(readU16(payload, 21) == 4)
        #expect(payload[23] == 1)
    }

    private func readU16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    private func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
    }

    private func readU64(_ data: Data, _ offset: Int) -> UInt64 {
        UInt64(readU32(data, offset)) << 32 | UInt64(readU32(data, offset + 4))
    }
}
