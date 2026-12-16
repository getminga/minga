/// Reads `{:packet, 4}` framed messages from the BEAM on a background thread.
///
/// Each message is a 4-byte big-endian length prefix followed by that many
/// bytes of payload. The payload may contain multiple concatenated commands
/// (the BEAM batches an entire render frame into one message). The shared Rust
/// core's framer reads the prefixes; Swift never frames the stream.

import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI
import os
import Synchronization

/// One packet from the BEAM, as both decoders saw it: the Rust core's deliveries, which decide every frame's commit and status, and the Swift decode the dispatcher stages with its content-only check.
package struct InboundPacket: Sendable {
    package let deliveries: MingaInboundDeliveries
    package let decoded: DecodedFrameEvent

    package init(deliveries: MingaInboundDeliveries, decoded: DecodedFrameEvent) {
        self.deliveries = deliveries
        self.decoded = decoded
    }
}

extension InboundPacket: ProtocolHandoffEvent {
    package func recordingActorHop() -> InboundPacket {
        guard case .frame(let frame) = decoded else { return self }
        return InboundPacket(deliveries: deliveries, decoded: .frame(frame.recordingActorHop()))
    }
}

/// The app's reader-to-main-actor handoff, which carries both decoders' view of each packet.
package typealias ProtocolEventHandoff = ProtocolHandoff<InboundPacket>

/// Reads the BEAM's `{:packet, 4}` stream on a background thread. The shared Rust core's framer splits it into packets; the reader decodes each payload for Swift staging and hands both to the main thread as one `InboundPacket`.
///
/// Defaults to stdin (BEAM is parent, spawned us). In bundle mode, the
/// BEAMProcessManager passes the child process's stdout pipe instead.
package final class ProtocolReader: @unchecked Sendable {
    // @unchecked: `thread` is a mutable var, written only by start() after the `running` Mutex admits it, and never read. `framer` is used only by the reader thread.
    private static let defaultMaxPayloadLength = FrameResourcePolicy.default.wire.payloadBytes

    private var thread: Thread?
    private let input: FileHandle
    private let decoder: @Sendable (Data) throws -> DecodedFrame
    private let handler: @Sendable (InboundPacket) -> Void
    private let onDisconnect: @Sendable () -> Void
    private let acquireAdmission: @Sendable () -> Bool
    private let cancelAdmission: @Sendable () -> Void
    private let maxPayloadLength: Int
    private let framer: MingaInboundFramer
    private let running = Mutex(false)

    /// Creates a reader that frames and decodes complete packets on its background thread, delivering one `InboundPacket` per packet.
    package init(
        input: FileHandle = .standardInput,
        maxPayloadLength: Int = ProtocolReader.defaultMaxPayloadLength,
        decoder: @escaping @Sendable (Data) throws -> DecodedFrame = { data in try decodeFrame(from: data) },
        handler: @escaping @Sendable (InboundPacket) -> Void,
        onDisconnect: @escaping @Sendable () -> Void,
        acquireAdmission: @escaping @Sendable () -> Bool = { true },
        cancelAdmission: @escaping @Sendable () -> Void = {}
    ) {
        self.input = input
        self.maxPayloadLength = maxPayloadLength
        self.decoder = decoder
        self.handler = handler
        self.onDisconnect = onDisconnect
        self.acquireAdmission = acquireAdmission
        self.cancelAdmission = cancelAdmission
        self.framer = MingaInboundFramer(maxPacketBytes: maxPayloadLength)
    }

    /// Start reading on a background thread.
    package func start() {
        let alreadyRunning = running.withLock { val -> Bool in
            if val { return true }
            val = true
            return false
        }
        guard !alreadyRunning else { return }

        let t = Thread { [weak self] in
            self?.readLoop()
        }
        t.name = "minga-protocol-reader"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    /// Stop the reader. Note: the thread blocks on read(), so this
    /// only takes effect after the current read completes or stdin closes.
    package func stop() {
        running.withLock { $0 = false }
        cancelAdmission()
    }

    // MARK: - Private

    /// Reads exactly `length` bytes even when the pipe splits them across writes; nil at end of input.
    private func readExactly(_ length: Int) throws -> Data? {
        guard length > 0 else { return Data() }
        guard var data = try input.read(upToCount: length), !data.isEmpty else { return nil }
        while data.count < length {
            guard let chunk = try input.read(upToCount: length - data.count), !chunk.isEmpty else { return nil }
            data.append(chunk)
        }
        return data
    }

    private func readLoop() {
        while running.withLock({ $0 }) {
            // FileHandle returns autoreleased NSData; drain each packet so read buffers do not live until this thread exits.
            guard autoreleasepool(invoking: readPacket) else { return }
        }
    }

    private func readPacket() -> Bool {
        // Reserve the sole reader-to-main slot before reading any payload bytes.
        guard acquireAdmission() else { return false }
        do {
            // The framer decides what the stream holds. The reader only sizes its reads by the declared length, so it never blocks past a packet or reads a refused payload.
            guard let header = try readExactly(4) else { return disconnect() }
            header.withUnsafeBytes { framer.push($0) }
            if case .tooLarge(let declared) = framer.next() {
                return disconnect(message: "Protocol payload length \(declared) exceeds \(maxPayloadLength); disconnecting to avoid stream desync")
            }
            let declared = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard let body = try readExactly(declared) else { return disconnect() }
            body.withUnsafeBytes { framer.push($0) }
        } catch {
            return disconnect(readError: error)
        }
        switch framer.next() {
        case .packet(let payload, let deliveries):
            deliver(payload: payload, deliveries: deliveries)
            return true
        case .tooLarge(let declared):
            return disconnect(message: "Protocol payload length \(declared) exceeds \(maxPayloadLength); disconnecting to avoid stream desync")
        case .needMore:
            return disconnect(message: "The framer refused a complete packet; disconnecting to avoid stream desync")
        }
    }

    private func deliver(payload: Data, deliveries: MingaInboundDeliveries) {
        os_signpost(.event, log: protocolLog, name: "ProtocolPayloadReceived", "bytes=%{public}d", payload.count)
        let decoded: DecodedFrameEvent
        do {
            let frame = try decoder(payload)
            os_signpost(
                .event,
                log: protocolLog,
                name: "ProtocolPayloadDecoded",
                "bytes=%{public}d copied=%{public}d allocations=%{public}d",
                frame.metrics.packetBytes,
                frame.metrics.bytesCopied,
                frame.metrics.allocations
            )
            decoded = .frame(frame)
        } catch let failure as DecodedFrameFailure {
            decoded = .failure(failure)
        } catch let error as ProtocolDecodeError {
            decoded = .failure(DecodedFrameFailure(
                error: error.unwrappedFrameFailure,
                envelope: error.frameEnvelope
            ))
        } catch {
            decoded = .failure(DecodedFrameFailure(error: .malformed, envelope: nil))
        }
        handler(InboundPacket(deliveries: deliveries, decoded: decoded))
    }

    private func disconnect(message: String? = nil, readError: (any Error)? = nil) -> Bool {
        // Intentional retirement can close the descriptor while the blocking read unwinds.
        let reportReadError = readError != nil && running.withLock { $0 }
        cancelAdmission()
        onDisconnect()
        if let message {
            PortLogger.report(.error, message, to: protocolLogger)
        } else if let readError, reportReadError {
            PortLogger.report(.error, "Protocol read failed", to: protocolLogger, privateDetail: readError.localizedDescription)
        }
        return false
    }
}
