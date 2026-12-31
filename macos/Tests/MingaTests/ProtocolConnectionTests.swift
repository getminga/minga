import MingaCore
import Foundation
import MingaProtocol
import MingaUI
import Testing

private final class FramingThreadCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var framedOnMain = true
    private var framedHops = -1
    private var deliveredHops = -1
    private var admitted = false
    private var framerSawAdmission = false

    func recordAdmission() {
        lock.lock()
        admitted = true
        lock.unlock()
    }

    func recordFramed(onMain: Bool, hops: Int) {
        lock.lock()
        framedOnMain = onMain
        framedHops = hops
        framerSawAdmission = admitted
        lock.unlock()
    }

    func recordDelivered(hops: Int) {
        lock.lock()
        deliveredHops = hops
        lock.unlock()
    }

    func snapshot() -> (framedOnMain: Bool, framedHops: Int, deliveredHops: Int, framerSawAdmission: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (framedOnMain, framedHops, deliveredHops, framerSawAdmission)
    }
}

/// Counts the packets a retired reader frames, by their byte counts, and holds the reader thread on the first one until released.
private final class HeldFramer: @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [Int] = []
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)

    func waitUntilHeld() -> Bool { entered.wait(timeout: .now() + 5) == .success }

    func releaseHeld() { release.signal() }

    func framed(_ packet: InboundPacket) {
        lock.lock()
        packets.append(packet.packetBytes)
        let first = packets.count == 1
        lock.unlock()
        if first {
            entered.signal()
            release.wait()
        }
    }

    func snapshot() -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return packets
    }
}

@Suite("ProtocolReader framing isolation")
struct ProtocolReaderDecodeIsolationTests {
    @Test("the core's framer decodes each packet off main before the actor handoff")
    func offMainDecode() throws {
        let payload = Data([OP_SET_LINK_CURSOR, 1])
        var stream = Data([0, 0, 0, UInt8(payload.count)])
        stream.append(payload)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("minga-framer-isolation-\(UUID().uuidString).bin")
        try stream.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let capture = FramingThreadCapture()
        let delivered = DispatchSemaphore(value: 0)
        let disconnected = DispatchSemaphore(value: 0)
        let handle = try FileHandle(forReadingFrom: url)
        let reader = ProtocolReader(
            input: handle,
            onFramed: { packet in
                capture.recordFramed(onMain: Thread.isMainThread, hops: packet.actorHopCount)
            },
            handler: { packet in
                capture.recordDelivered(hops: packet.actorHopCount)
                delivered.signal()
            },
            onDisconnect: { _ in disconnected.signal() },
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
        #expect(!result.framedOnMain)
        #expect(result.framedHops == 0)
        #expect(result.deliveredHops == 0)
        #expect(result.framerSawAdmission)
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

    @Test("multiple framed packets reach one main-actor consumer in wire order")
    func preservesPacketOrder() async throws {
        // Each packet has its own length, so the consumer can tell them apart by the byte count the framer reports.
        let packets = [
            Data([OP_SET_LINK_CURSOR, 1]),
            Data([OP_SET_WINDOW_BG, 1, 2, 3]),
            Data([OP_COMMIT_FRAME, 0, 0, 0, 7, 0, 0, 0, 9])
        ]
        let framer = RecordedPacketFramer()
        let frames = packets.map { framer.packet($0) }
        let received = AsyncStream.makeStream(of: InboundPacket.self)
        let handoff = ProtocolEventHandoff { received.continuation.yield($0) }

        let consumer = Task { @MainActor in
            var sizes: [Int] = []
            var hops: [Int] = []
            for await packet in received.stream {
                sizes.append(packet.packetBytes)
                hops.append(packet.actorHopCount)
                if sizes.count == packets.count { break }
            }
            return (sizes, hops)
        }

        for frame in frames {
            #expect(handoff.acquireAdmission())
            handoff.deliver(frame)
        }

        let result = await consumer.value
        handoff.cancel()
        #expect(result.0 == packets.map(\.count))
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

    @Test("startup delivers well-formed and malformed packets in FIFO order")
    @MainActor func startupPreservesEventOrder() async throws {
        let input = Pipe()
        let output = Pipe()
        let received = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .unbounded)
        let connection = try ProtocolConnection(
            connectionID: 1,
            readHandle: input.fileHandleForReading,
            writeHandle: output.fileHandleForWriting,
            isCurrent: { $0 == 1 },
            consume: { packet, _ in received.continuation.yield(packet.packetBytes) },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _, _ in }
        )
        connection.start()

        // The middle packet is a truncated set_link_cursor: the core's framer still hands it on, for the core to refuse. Each packet has its own length, so the order shows in the byte counts.
        var packets = framed(Data([OP_SET_LINK_CURSOR, 1]))
        packets.append(framed(Data([OP_SET_LINK_CURSOR])))
        packets.append(framed(Data([OP_SET_WINDOW_BG, 1, 2, 3])))
        try input.fileHandleForWriting.write(contentsOf: packets)

        var iterator = received.stream.makeAsyncIterator()
        let first = await iterator.next()
        let second = await iterator.next()
        let third = await iterator.next()

        #expect(first == 2)
        #expect(second == 1)
        #expect(third == 4)

        connection.stop()
        input.fileHandleForWriting.closeFile()
        output.fileHandleForReading.closeFile()
        received.continuation.finish()
    }

    @Test("a packet reaching a nested raw key turn still occupies the only reader slot", .timeLimit(.minutes(1)))
    @MainActor func nestedDeliveryWaitsForRawKey() async throws {
        let input = Pipe()
        let output = Pipe()
        var turns: [String] = []
        let received = AsyncStream.makeStream(of: Int.self)
        let connection = try ProtocolConnection(
            connectionID: 1,
            readHandle: input.fileHandleForReading,
            writeHandle: output.fileHandleForWriting,
            isCurrent: { $0 == 1 },
            consume: { packet, _ in
                turns.append("frame \(packet.packetBytes)")
                received.continuation.yield(packet.packetBytes)
            },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _, _ in }
        )
        defer {
            connection.stop()
            input.fileHandleForWriting.closeFile()
            output.fileHandleForReading.closeFile()
            received.continuation.finish()
        }

        connection.handoff.beginKeyCapture()
        connection.handoff.beginKeyCapture()
        connection.start()
        try input.fileHandleForWriting.write(contentsOf:
            framed(Data([OP_SET_LINK_CURSOR, 1])) + framed(Data([OP_SET_WINDOW_BG, 1, 2, 3]))
        )
        connection.waitForBlockedReaderAdmissionForTesting()
        await withCheckedContinuation { continuation in
            MainRunLoopAction { continuation.resume() }.enqueue()
        }
        #expect(turns.isEmpty)
        connection.handoff.endKeyCapture()
        await withCheckedContinuation { continuation in
            MainRunLoopAction { continuation.resume() }.enqueue()
        }
        #expect(turns.isEmpty)

        turns.append("key")
        connection.handoff.endKeyCapture()
        var frames = received.stream.makeAsyncIterator()
        #expect(await frames.next() == 2)
        #expect(await frames.next() == 4)
        #expect(turns == ["key", "frame 2", "frame 4"])
    }

    @Test("one connected-mode socket carries frames both ways through EAGAIN, and stop sends the core EOF", .timeLimit(.minutes(1)))
    @MainActor func connectedModeSocketCarriesBothDirections() async throws {
        let socket = try ProtocolSocketPair.make()
        let core = socket.coreEnd
        let readDescriptor = socket.readHandle.fileDescriptor
        let received = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .unbounded)
        let connection = try ProtocolConnection(
            connectionID: 1,
            readHandle: socket.readHandle,
            writeHandle: socket.writeHandle,
            isCurrent: { $0 == 1 },
            consume: { packet, _ in received.continuation.yield(packet.packetBytes) },
            onTransportFailure: { _ in Issue.record("The socket write side failed") },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _, _ in }
        )
        // The encoder's O_NONBLOCK reaches the reader too, because both descriptors share one open socket.
        #expect(fcntl(readDescriptor, F_GETFL) & O_NONBLOCK != 0)
        let frame = framed(Data([OP_SET_LINK_CURSOR, 1]))
        try core.write(contentsOf: frame.prefix(5))
        connection.start()

        // Once the reader has taken every available byte, its next read finds the socket empty and gets EAGAIN; it must wait for the rest, not disconnect.
        var unread: Int32 = 1
        while unread > 0 {
            var length = socklen_t(MemoryLayout<Int32>.size)
            #expect(getsockopt(readDescriptor, SOL_SOCKET, SO_NREAD, &unread, &length) == 0)
            await Task.yield()
        }
        try core.write(contentsOf: frame.dropFirst(5))
        var iterator = received.stream.makeAsyncIterator()
        #expect(await iterator.next() == frame.count - 4)

        #expect(connection.encoder.send(.ready(cols: 80, rows: 24)) == .accepted)
        let header = try #require(try core.read(upToCount: 4))
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        #expect(length > 0)
        #expect(try core.read(upToCount: length)?.count == length)

        connection.stop()
        // Both app descriptors refer to one socket; stop must still end the core's stream.
        #expect(try core.readToEnd() == nil)
        try core.close()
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
            isCurrent: { $0 == 41 },
            consume: { packet, connectionID in
                dispatcher.dispatch(packet, connectionID: connectionID)
            },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _, _ in }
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
            isCurrent: { _ in true },
            consume: { _, _ in },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _, _ in }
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
            isCurrent: { _ in true },
            consume: { _, _ in },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, connectionID, _ in disconnects.continuation.yield(connectionID) }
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
            isCurrent: { $0 == currentConnectionID },
            consume: consume,
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _, _ in }
        )
        oldConnection.start()
        try oldInput.fileHandleForWriting.write(contentsOf: framed(Data([OP_SET_LINK_CURSOR, 1])))
        oldConnection.waitForBlockedReaderAdmissionForTesting()

        let replacementCandidate = ProtocolConnection.replacing(
            oldConnection,
            connectionID: 2,
            readHandle: replacementInput.fileHandleForReading,
            writeHandle: replacementOutput.fileHandleForWriting,
            invalidate: { currentConnectionID = 2 },
            isCurrent: { $0 == currentConnectionID },
            consume: consume,
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _, _ in },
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
            isCurrent: { $0 == currentConnectionID },
            consume: { _, _ in },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { encoder, connectionID, _ in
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
            isCurrent: { $0 == currentConnectionID },
            consume: { _, _ in },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { encoder, connectionID, _ in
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

    @Test("a retired reader that is still unwinding keeps its descriptor and never reads the replacement's bytes", .timeLimit(.minutes(1)))
    @MainActor func retiredReaderUnwindsWithoutTouchingReplacement() async throws {
        let oldSocket = try ProtocolSocketPair.make()
        let oldDescriptor = oldSocket.readHandle.fileDescriptor
        let held = HeldFramer()
        var currentConnectionID: UInt64 = 1
        let oldConnection = try ProtocolConnection(
            connectionID: 1,
            readHandle: oldSocket.readHandle,
            writeHandle: oldSocket.writeHandle,
            isCurrent: { $0 == currentConnectionID },
            consume: { _, _ in },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _, _ in },
            onFramed: { held.framed($0) }
        )
        oldConnection.start()
        // A second frame waits behind the held one; a reader that kept reading after retirement would frame it.
        var oldPackets = framed(Data([OP_SET_WINDOW_BG, 1, 2, 3]))
        oldPackets.append(framed(Data([OP_SET_WINDOW_BG, 4, 5, 6])))
        try oldSocket.coreEnd.write(contentsOf: oldPackets)
        #expect(held.waitUntilHeld())

        oldConnection.stop()
        // The old reader is still holding its framed packet, so it still owns its descriptor and the replacement cannot be given that number.
        #expect(!oldConnection.isReaderClosedForTesting)
        #expect(fcntl(oldDescriptor, F_GETFD) != -1)

        currentConnectionID = 2
        let replacementSocket = try ProtocolSocketPair.make()
        #expect(replacementSocket.readHandle.fileDescriptor != oldDescriptor)
        let received = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .unbounded)
        let replacement = try ProtocolConnection(
            connectionID: 2,
            readHandle: replacementSocket.readHandle,
            writeHandle: replacementSocket.writeHandle,
            isCurrent: { $0 == currentConnectionID },
            consume: { packet, _ in received.continuation.yield(packet.packetBytes) },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _, _ in }
        )
        replacement.start()

        held.releaseHeld()
        while !oldConnection.isReaderClosedForTesting { await Task.yield() }

        // Written after the old reader closed its descriptor, so a new socket may now reuse the old number; only the replacement reads it.
        try replacementSocket.coreEnd.write(contentsOf: framed(Data([OP_SET_LINK_CURSOR, 1])))
        var iterator = received.stream.makeAsyncIterator()
        // Only the replacement's two-byte packet arrives, and the old reader framed only its first four-byte packet.
        #expect(await iterator.next() == 2)
        #expect(held.snapshot() == [4])
        // Retirement ended the old core's stream even though the reader closed its own descriptor later.
        #expect(try oldSocket.coreEnd.readToEnd() == nil)

        replacement.stop()
        try oldSocket.coreEnd.close()
        try replacementSocket.coreEnd.close()
        received.continuation.finish()
    }
}
