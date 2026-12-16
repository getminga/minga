import MingaCore
import Foundation
import MingaProtocol
import MingaUI
import Testing

private final class DecodeThreadCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var decodedOnMain = true
    private var hops = 0
    private var admitted = false
    private var decoderSawAdmission = false

    func recordAdmission() {
        lock.lock()
        admitted = true
        lock.unlock()
    }

    func record(decodedOnMain: Bool, hops: Int) {
        lock.lock()
        self.decodedOnMain = decodedOnMain
        self.hops = hops
        decoderSawAdmission = admitted
        lock.unlock()
    }

    func snapshot() -> (decodedOnMain: Bool, hops: Int, decoderSawAdmission: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (decodedOnMain, hops, decoderSawAdmission)
    }
}

@Suite("ProtocolReader decode isolation")
struct ProtocolReaderDecodeIsolationTests {
    @Test("binary decoding executes off main before the actor handoff")
    func offMainDecode() throws {
        let payload = Data([OP_SET_LINK_CURSOR, 1])
        var stream = Data([0, 0, 0, UInt8(payload.count)])
        stream.append(payload)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("minga-decoder-isolation-\(UUID().uuidString).bin")
        try stream.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let capture = DecodeThreadCapture()
        let delivered = DispatchSemaphore(value: 0)
        let disconnected = DispatchSemaphore(value: 0)
        let handle = try FileHandle(forReadingFrom: url)
        let reader = ProtocolReader(
            input: handle,
            decoder: { data in
                let onMain = Thread.isMainThread
                let frame = try decodeFrame(from: data)
                capture.record(decodedOnMain: onMain, hops: frame.metrics.actorHopCount)
                return frame
            },
            handler: { packet in
                if case .frame(let frame) = packet.decoded {
                    capture.record(decodedOnMain: capture.snapshot().decodedOnMain, hops: frame.metrics.actorHopCount)
                }
                delivered.signal()
            },
            onDisconnect: { disconnected.signal() },
            acquireAdmission: {
                capture.recordAdmission()
                return true
            }
        )

        reader.start()
        #expect(delivered.wait(timeout: .now() + 2) == .success)
        #expect(disconnected.wait(timeout: .now() + 2) == .success)
        try handle.close()

        let result = capture.snapshot()
        #expect(!result.decodedOnMain)
        #expect(result.hops == 0)
        #expect(result.decoderSawAdmission)
    }
}

@Suite("Ordered protocol event handoff")
struct ProtocolEventHandoffTests {
    @Test("handoff keeps immutable connection identity")
    func keepsConnectionIdentity() {
        let old = ProtocolEventHandoff(connectionID: 41, consume: { _ in })
        let replacement = ProtocolEventHandoff(connectionID: 42, consume: { _ in })

        #expect(old.connectionID == 41)
        #expect(replacement.connectionID == 42)
        old.cancel()
        replacement.cancel()
    }

    @Test("multiple decoded packets reach one main-actor consumer in wire order")
    func preservesPacketOrder() async throws {
        let packets = [
            Data([OP_SET_LINK_CURSOR, 1]),
            Data([OP_SET_CURSOR_SHAPE, 0]),
            Data([OP_COMMIT_FRAME, 0, 0, 0, 7, 0, 0, 0, 9])
        ]
        let framer = RecordedPacketFramer()
        let frames = packets.map { framer.packet($0) }
        let received = AsyncStream.makeStream(of: InboundPacket.self)
        let handoff = ProtocolEventHandoff { received.continuation.yield($0) }

        let consumer = Task { @MainActor in
            var opcodes: [UInt8] = []
            var hops: [Int] = []
            for await packet in received.stream {
                guard case .frame(let frame) = packet.decoded else { continue }
                opcodes.append(contentsOf: frame.commands.map(\.opcode))
                hops.append(frame.metrics.actorHopCount)
                if opcodes.count == packets.count { break }
            }
            return (opcodes, hops)
        }

        for frame in frames {
            #expect(handoff.acquireAdmission())
            handoff.deliver(frame)
        }

        let result = await consumer.value
        handoff.cancel()
        #expect(result.0 == [OP_SET_LINK_CURSOR, OP_SET_CURSOR_SHAPE, OP_COMMIT_FRAME])
        #expect(result.1 == [1, 1, 1])
    }

    @Test("cancelled handoff cannot deliver stale events")
    func cancelledHandoffDropsStaleDelivery() async throws {
        let receivedEvents = AsyncStream.makeStream(of: InboundPacket.self)
        let handoff = ProtocolEventHandoff { receivedEvents.continuation.yield($0) }
        let frame = RecordedPacketFramer().packet(Data([OP_SET_LINK_CURSOR, 1]))
        #expect(handoff.acquireAdmission())
        handoff.cancel()
        handoff.deliver(frame)

        await withCheckedContinuation { continuation in
            MainRunLoopAction { continuation.resume() }.enqueue()
        }
        receivedEvents.continuation.finish()
        var received = 0
        for await _ in receivedEvents.stream { received += 1 }
        #expect(received == 0)
    }

    @Test("cancellation wakes a producer blocked behind the capacity-one slot")
    func cancellationWakesAdmission() async {
        let handoff = ProtocolEventHandoff(consume: { _ in })
        #expect(handoff.acquireAdmission())

        let blocked = Task.detached { handoff.acquireAdmission() }
        handoff.cancel()

        #expect(await blocked.value == false)
        #expect(handoff.acquireAdmission() == false)
    }
}

@MainActor
private final class StatusRecorder {
    var packets: [Data] = []
    func append(_ packet: Data) { packets.append(packet) }
}

@Suite("Protocol connection lifecycle")
struct ProtocolConnectionTests {
    private enum ReceivedEvent: Equatable {
        case frame(UInt8)
        case failure
    }

    private func framed(_ payload: Data) -> Data {
        let length = UInt32(payload.count)
        var packet = Data([
            UInt8((length >> 24) & 0xFF),
            UInt8((length >> 16) & 0xFF),
            UInt8((length >> 8) & 0xFF),
            UInt8(length & 0xFF)
        ])
        packet.append(payload)
        return packet
    }

    @Test("startup delivers frames and decode failures in FIFO order")
    @MainActor func startupPreservesEventOrder() async throws {
        let input = Pipe()
        let output = Pipe()
        let received = AsyncStream.makeStream(of: ReceivedEvent.self, bufferingPolicy: .unbounded)
        let connection = try ProtocolConnection(
            connectionID: 1,
            readHandle: input.fileHandleForReading,
            writeHandle: output.fileHandleForWriting,
            resourcePolicy: .default,
            isCurrent: { $0 == 1 },
            consume: { packet, _ in
                switch packet.decoded {
                case .frame(let frame):
                    received.continuation.yield(.frame(frame.commands[0].opcode))
                case .failure:
                    received.continuation.yield(.failure)
                }
            },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _ in }
        )
        connection.start()

        var packets = framed(Data([OP_SET_LINK_CURSOR, 1]))
        packets.append(framed(Data([OP_SET_LINK_CURSOR])))
        packets.append(framed(Data([OP_SET_CURSOR_SHAPE, 0])))
        try input.fileHandleForWriting.write(contentsOf: packets)

        var iterator = received.stream.makeAsyncIterator()
        let first = await iterator.next()
        let second = await iterator.next()
        let third = await iterator.next()

        #expect(first == .frame(OP_SET_LINK_CURSOR))
        #expect(second == .failure)
        #expect(third == .frame(OP_SET_CURSOR_SHAPE))

        connection.stop()
        input.fileHandleForWriting.closeFile()
        output.fileHandleForReading.closeFile()
        received.continuation.finish()
    }

    @Test("controlled pipe carries a correlated decode failure through the production dispatcher path", .timeLimit(.minutes(1)))
    @MainActor func controlledPipeRejectsMalformedFrameImmediately() async throws {
        let input = Pipe()
        let output = Pipe()
        let gui = GUIState()
        let statuses = StatusRecorder()
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            frameAuthority: EditorCoreSession { statuses.append($0) },
            applicationEffectSink: { _ in }
        )
        dispatcher.replaceConnection(with: 41)
        let results = AsyncStream.makeStream(
            of: FrameTransactionResult.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        dispatcher.onTransactionResult = { results.continuation.yield($0) }
        let connection = try ProtocolConnection(
            connectionID: 41,
            readHandle: input.fileHandleForReading,
            writeHandle: output.fileHandleForWriting,
            resourcePolicy: .default,
            isCurrent: { $0 == 41 },
            consume: { packet, connectionID in
                dispatcher.dispatch(packet, connectionID: connectionID)
            },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _ in }
        )
        connection.start()

        var payload = Data([
            OP_BEGIN_FRAME,
            0, 0, 0, 7,
            0, 0, 0, 3,
            0, 0, 0, 9,
        ])
        payload.append(0xFF)
        try input.fileHandleForWriting.write(contentsOf: framed(payload))

        var iterator = results.stream.makeAsyncIterator()
        #expect(await iterator.next() == .rejected(
            generation: 9,
            frameSeq: 7,
            lastAppliedFrameSeq: 0,
            reason: GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue,
            disposition: GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
        ))
        #expect(dispatcher.openFrameSeq == nil)
        #expect(gui.resyncState.pending)
        // The core wrote exactly one length-prefixed frame_rejected status for the frame.
        #expect(statuses.packets.map { $0.dropFirst(4).first } == [OP_FRAME_REJECTED])

        connection.stop()
        input.fileHandleForWriting.closeFile()
        output.fileHandleForReading.closeFile()
        results.continuation.finish()
    }

    @Test("stop wakes a reader blocked behind capacity-one admission and is idempotent", .timeLimit(.minutes(1)))
    @MainActor func stopWakesBlockedAdmission() throws {
        let input = Pipe()
        let output = Pipe()
        let connection = try ProtocolConnection(
            connectionID: 1,
            readHandle: input.fileHandleForReading,
            writeHandle: output.fileHandleForWriting,
            resourcePolicy: .default,
            isCurrent: { _ in true },
            consume: { _, _ in },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _ in }
        )
        connection.start()

        var packets = framed(Data([OP_SET_LINK_CURSOR, 1]))
        packets.append(framed(Data([OP_SET_CURSOR_SHAPE, 0])))
        try input.fileHandleForWriting.write(contentsOf: packets)
        connection.waitForBlockedReaderAdmissionForTesting()

        connection.stop()
        connection.stop()
        #expect(connection.isStoppedForTesting)

        input.fileHandleForWriting.closeFile()
        output.fileHandleForReading.closeFile()
    }

    @Test("stop returns while the reader is blocked and pipe closure releases the retired callback", .timeLimit(.minutes(1)))
    @MainActor func blockedReadTeardownIsNonblocking() async throws {
        let input = Pipe()
        let output = Pipe()
        let disconnects = AsyncStream.makeStream(of: UInt64.self, bufferingPolicy: .unbounded)
        let connection = try ProtocolConnection(
            connectionID: 7,
            readHandle: input.fileHandleForReading,
            writeHandle: output.fileHandleForWriting,
            resourcePolicy: .default,
            isCurrent: { _ in true },
            consume: { _, _ in },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, connectionID in disconnects.continuation.yield(connectionID) }
        )
        connection.start()
        connection.waitForReaderAdmissionForTesting()

        connection.stop()
        #expect(connection.isStoppedForTesting)
        input.fileHandleForWriting.closeFile()

        var iterator = disconnects.stream.makeAsyncIterator()
        #expect(await iterator.next() == 7)
        output.fileHandleForReading.closeFile()
        disconnects.continuation.finish()
    }

    @Test("replacement cancels queued retired delivery before new delivery starts", .timeLimit(.minutes(1)))
    @MainActor func replacementCancelsRetiredConsumer() async throws {
        let oldInput = Pipe()
        let oldOutput = Pipe()
        let replacementInput = Pipe()
        let replacementOutput = Pipe()
        let delivered = AsyncStream.makeStream(of: UInt64.self, bufferingPolicy: .unbounded)
        var receivedConnectionIDs: [UInt64] = []
        var currentConnectionID: UInt64 = 1

        let consume: ProtocolConnection.Consumer = { _, connectionID in
            receivedConnectionIDs.append(connectionID)
            delivered.continuation.yield(connectionID)
        }
        let oldConnection = try ProtocolConnection(
            connectionID: 1,
            readHandle: oldInput.fileHandleForReading,
            writeHandle: oldOutput.fileHandleForWriting,
            resourcePolicy: .default,
            isCurrent: { $0 == currentConnectionID },
            consume: consume,
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _ in }
        )
        oldConnection.start()
        try oldInput.fileHandleForWriting.write(contentsOf: framed(Data([OP_SET_LINK_CURSOR, 1])))
        oldConnection.waitForBlockedReaderAdmissionForTesting()

        let replacementCandidate = ProtocolConnection.replacing(
            oldConnection,
            connectionID: 2,
            readHandle: replacementInput.fileHandleForReading,
            writeHandle: replacementOutput.fileHandleForWriting,
            resourcePolicy: .default,
            invalidate: { currentConnectionID = 2 },
            isCurrent: { $0 == currentConnectionID },
            consume: consume,
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _ in },
            onInitializationFailure: { _ in Issue.record("replacement construction unexpectedly failed") }
        )
        let replacement = try #require(replacementCandidate)
        replacement.start()
        try replacementInput.fileHandleForWriting.write(contentsOf: framed(Data([OP_SET_CURSOR_SHAPE, 0])))

        var iterator = delivered.stream.makeAsyncIterator()
        #expect(await iterator.next() == 2)
        await Task.yield()
        #expect(receivedConnectionIDs == [2])

        replacement.stop()
        oldInput.fileHandleForWriting.closeFile()
        replacementInput.fileHandleForWriting.closeFile()
        oldOutput.fileHandleForReading.closeFile()
        replacementOutput.fileHandleForReading.closeFile()
        delivered.continuation.finish()
    }

    @Test("a delayed retired disconnect cannot retire the replacement encoder", .timeLimit(.minutes(1)))
    @MainActor func replacementCapturesRetiredEncoder() async throws {
        let oldInput = Pipe()
        let oldOutput = Pipe()
        let replacementInput = Pipe()
        let replacementOutput = Pipe()
        let disconnects = AsyncStream.makeStream(of: UInt64.self, bufferingPolicy: .unbounded)
        var currentConnectionID: UInt64 = 1

        let oldConnection = try ProtocolConnection(
            connectionID: 1,
            readHandle: oldInput.fileHandleForReading,
            writeHandle: oldOutput.fileHandleForWriting,
            resourcePolicy: .default,
            isCurrent: { $0 == currentConnectionID },
            consume: { _, _ in },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { encoder, connectionID in
                encoder.disconnect(reason: .unexpectedPeerClosure)
                disconnects.continuation.yield(connectionID)
            }
        )
        oldConnection.start()
        oldConnection.waitForReaderAdmissionForTesting()
        oldConnection.stop()

        currentConnectionID = 2
        let replacement = try ProtocolConnection(
            connectionID: 2,
            readHandle: replacementInput.fileHandleForReading,
            writeHandle: replacementOutput.fileHandleForWriting,
            resourcePolicy: .default,
            isCurrent: { $0 == currentConnectionID },
            consume: { _, _ in },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { encoder, connectionID in
                encoder.disconnect(reason: .unexpectedPeerClosure)
                disconnects.continuation.yield(connectionID)
            }
        )
        replacement.start()
        replacement.waitForReaderAdmissionForTesting()

        oldInput.fileHandleForWriting.closeFile()
        var iterator = disconnects.stream.makeAsyncIterator()
        #expect(await iterator.next() == 1)

        replacement.encoder.send(.ready(cols: 80, rows: 24))
        #expect(replacement.encoder.waitForPendingWritesForTesting())
        replacementOutput.fileHandleForWriting.closeFile()
        #expect(replacementOutput.fileHandleForReading.readDataToEndOfFile().isEmpty == false)

        replacement.stop()
        replacementInput.fileHandleForWriting.closeFile()
        oldOutput.fileHandleForReading.closeFile()
        disconnects.continuation.finish()
    }
}
