/// Reads `{:packet, 4}` framed messages from the editor core on a background thread.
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

/// Why a protocol reader stopped reading.
package enum ProtocolReaderDisconnect: Equatable, Sendable {
    /// The stream ended or a read failed.
    case closed
    /// A header announced a length no frame can have, so the core wrote something that is not a frame.
    /// `preview` holds the first bytes received, printable and truncated.
    case unexpectedOutput(preview: String)
}

/// One packet from the BEAM, as the shared Rust core's framer decoded it on the reader thread: its deliveries, and the packet the reader settled ahead of time from them and prepared for publication, which the main thread installs (#5804). The core alone decides every frame's commit and status; Swift never decodes the packet.
package struct InboundPacket: Sendable {
    package let deliveries: MingaInboundDeliveries
    /// The packet the reader thread prepared from `deliveries`, or nil when it had nothing to prepare on, so the main thread settles the deliveries itself.
    package let prepared: PreparedPacket?
    /// The packet's payload length, for telemetry.
    package let packetBytes: Int
    /// How many actor hops the packet made on its way to the main thread.
    package let actorHopCount: Int

    package init(deliveries: MingaInboundDeliveries, prepared: PreparedPacket? = nil, packetBytes: Int = 0, actorHopCount: Int = 0) {
        self.deliveries = deliveries
        self.prepared = prepared
        self.packetBytes = packetBytes
        self.actorHopCount = actorHopCount
    }
}

extension InboundPacket: ProtocolHandoffEvent {
    package func recordingActorHop() -> InboundPacket {
        InboundPacket(deliveries: deliveries, prepared: prepared, packetBytes: packetBytes, actorHopCount: actorHopCount + 1)
    }
}

/// The app's reader-to-main-actor handoff, which carries each packet's core deliveries.
package typealias ProtocolEventHandoff = ProtocolHandoff<InboundPacket>

/// Reads the core's `{:packet, 4}` stream on a background thread. The shared Rust core's framer splits it into packets and decodes each into deliveries, which the reader hands to the main thread as one `InboundPacket`.
///
/// Defaults to stdin (BEAM is parent, spawned us). In bundle mode, the
/// BEAMProcessManager passes its end of the protocol socket instead.
///
/// The reader owns its input once constructed: it closes the handle itself, after its thread has left the read loop (or in `stop()` when the thread never started). Nothing else may close the input, because a descriptor number closed under a waiting reader can be reused by a replacement connection, and the old reader would then consume the new connection's bytes. `stop()` wakes a waiting reader through a private wake pipe, which works the same for a socket and a pipe.
package final class ProtocolReader: @unchecked Sendable {
    // @unchecked: `thread` is a mutable var, written only by start() after the `state` Mutex admits it, and never read. `framer` is used only by the reader thread.
    /// The frame byte limit macOS advertises (`RESOURCE_MAX_FRAME_BYTES`); the BEAM never sends a longer packet.
    package static let defaultMaxPayloadLength = Int(RESOURCE_MAX_FRAME_BYTES)

    private var thread: Thread?
    /// Owned: closed only by `closeOwnedDescriptors()`.
    private let input: FileHandle
    /// Captured at construction, while the handle is open, because `FileHandle.fileDescriptor` raises after a close.
    /// Reads use it directly: FileHandle reads fail on a nonblocking descriptor and wait for a full count.
    private let descriptor: Int32
    private let handler: @Sendable (InboundPacket) -> Void
    private let onFramed: @Sendable (InboundPacket) -> Void
    private let prepare: @Sendable (MingaInboundDeliveries) -> PreparedPacket?
    private let onDisconnect: @Sendable (ProtocolReaderDisconnect) -> Void
    private let acquireAdmission: @Sendable () -> Bool
    private let cancelAdmission: @Sendable () -> Void
    private let maxPayloadLength: Int
    private let framer: MingaInboundFramer
    /// Read end and write end of the wake pipe; -1 when it could not be created, which leaves only end of input to stop a waiting read.
    private let wakeRead: Int32
    private let wakeWrite: Int32

    private struct Lifecycle {
        var running = false
        var started = false
        /// The input and the wake pipe are closed; the wake pipe must not be written.
        var closed = false
    }

    private let state = Mutex(Lifecycle())

    /// Creates a reader that frames complete packets through the core's framer on its background thread, delivering one `InboundPacket` per packet. `prepare` settles each packet's deliveries ahead of time on the reader thread and prepares them for publication (`FramePreparer.prepare(_:)`), so the main thread only installs them. `onFramed` sees each packet on the reader thread once the framer has read and prepared it and before `handler` hands it on; tests use it to observe or hold the reader there.
    package init(
        input: FileHandle = .standardInput,
        maxPayloadLength: Int = ProtocolReader.defaultMaxPayloadLength,
        prepare: @escaping @Sendable (MingaInboundDeliveries) -> PreparedPacket? = { _ in nil },
        onFramed: @escaping @Sendable (InboundPacket) -> Void = { _ in },
        handler: @escaping @Sendable (InboundPacket) -> Void,
        onDisconnect: @escaping @Sendable (ProtocolReaderDisconnect) -> Void,
        acquireAdmission: @escaping @Sendable () -> Bool = { true },
        cancelAdmission: @escaping @Sendable () -> Void = {}
    ) {
        self.input = input
        self.descriptor = input.fileDescriptor
        self.maxPayloadLength = maxPayloadLength
        self.handler = handler
        self.onFramed = onFramed
        self.prepare = prepare
        self.onDisconnect = onDisconnect
        self.acquireAdmission = acquireAdmission
        self.cancelAdmission = cancelAdmission
        self.framer = MingaInboundFramer(maxPacketBytes: maxPayloadLength)
        var wake: [Int32] = [-1, -1]
        if pipe(&wake) == 0 {
            for descriptor in wake {
                _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
                _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
            }
        } else {
            PortLogger.report(.warning, "Protocol reader could not create its wake pipe; stopping waits for end of input", to: protocolLogger)
        }
        wakeRead = wake[0]
        wakeWrite = wake[1]
    }

    deinit {
        state.withLock { lifecycle in
            guard !lifecycle.closed else { return }
            lifecycle.closed = true
            closeWakePipe()
        }
    }

    /// Start reading on a background thread.
    package func start() {
        let admitted = state.withLock { lifecycle -> Bool in
            guard !lifecycle.started, !lifecycle.closed else { return false }
            lifecycle.started = true
            lifecycle.running = true
            return true
        }
        guard admitted else { return }

        let t = Thread { [weak self] in
            self?.readLoop()
        }
        t.name = "minga-protocol-reader"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    /// Stop the reader. A waiting read returns at once and the thread closes the input when it leaves its loop; a reader that never started closes it here.
    package func stop() {
        let closeNow = state.withLock { lifecycle -> Bool in
            lifecycle.running = false
            guard !lifecycle.closed else { return false }
            if lifecycle.started {
                // The byte stays unread, so every later wait also returns at once.
                var byte: UInt8 = 1
                _ = Darwin.write(wakeWrite, &byte, 1)
                return false
            }
            lifecycle.closed = true
            return true
        }
        cancelAdmission()
        if closeNow { closeOwnedDescriptors() }
    }

    /// True once the input is closed; tests use it to tell when a stopped reader has finished unwinding.
    package var isClosedForTesting: Bool { state.withLock { $0.closed } }

    // MARK: - Private

    /// Reads a complete header or payload even when the transport splits it across writes.
    private func readExactly(_ length: Int) throws -> Data? {
        var data = Data(count: length)
        var filled = 0
        while filled < length {
            let count = try data.withUnsafeMutableBytes { buffer in
                try readAvailable(into: buffer.baseAddress!.advanced(by: filled), count: length - filled, timeout: -1)
            }
            guard count > 0 else { return nil }
            filled += count
        }
        return data
    }

    /// Returns at least one byte, or 0 at end of stream, after `stop()`, or when `timeout` (milliseconds, -1 for none) passes first.
    ///
    /// Waits in `poll` on the input and the wake pipe before every read, so a blocking pipe and a nonblocking socket behave the same. On the connected-mode socket the input is nonblocking, because the reader and the encoder use duplicates of one open socket and share the encoder's `O_NONBLOCK`.
    private func readAvailable(into pointer: UnsafeMutableRawPointer, count: Int, timeout: Int32) throws -> Int {
        while true {
            var waits = [
                pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)
            ]
            let ready = poll(&waits, 2, timeout)
            if ready < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if ready == 0 || waits[1].revents != 0 { return 0 }
            let result = Darwin.read(descriptor, pointer, count)
            if result >= 0 { return result }
            let error = errno
            if error == EINTR || error == EAGAIN { continue }
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
    }

    /// Reads whatever follows an invalid header for the diagnostic, waiting briefly but never for a full buffer.
    private func peekAvailable(upTo limit: Int) -> Data {
        var bytes = Data(count: limit)
        let count = (try? bytes.withUnsafeMutableBytes { try readAvailable(into: $0.baseAddress!, count: limit, timeout: 50) }) ?? 0
        return bytes.prefix(count)
    }

    /// Closes the input and the wake pipe exactly once, after no read can start.
    private func closeAfterLoop() {
        let closeNow = state.withLock { lifecycle -> Bool in
            guard !lifecycle.closed else { return false }
            lifecycle.closed = true
            return true
        }
        if closeNow { closeOwnedDescriptors() }
    }

    private func closeOwnedDescriptors() {
        closeWakePipe()
        do {
            try input.close()
        } catch {
            PortLogger.report(.warning, "Failed to close retired protocol input", to: protocolLogger, privateDetail: error.localizedDescription)
        }
    }

    private func closeWakePipe() {
        for descriptor in [wakeRead, wakeWrite] where descriptor >= 0 {
            Darwin.close(descriptor)
        }
    }

    static let previewByteLimit = 64

    /// Renders stray bytes for a diagnostic: printable ASCII as is, common whitespace escaped, anything else as `.`.
    package static func preview(of bytes: Data) -> String {
        var text = ""
        for byte in bytes.prefix(previewByteLimit) {
            switch byte {
            case 0x0A: text += "\\n"
            case 0x0D: text += "\\r"
            case 0x09: text += "\\t"
            case 0x22: text += "\\\""
            case 0x5C: text += "\\\\"
            case 0x20...0x7E: text.append(Character(Unicode.Scalar(byte)))
            default: text += "."
            }
        }
        return bytes.count > previewByteLimit ? text + "…" : text
    }

    private func readLoop() {
        defer { closeAfterLoop() }
        while state.withLock({ $0.running }) {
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
                return unexpectedOutput(header: header, declared: declared)
            }
            let declared = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard let body = try readExactly(declared) else { return disconnect() }
            body.withUnsafeBytes { framer.push($0) }
        } catch {
            return disconnect(readError: error)
        }
        switch framer.next() {
        case .packet(let byteCount, let deliveries):
            os_signpost(.event, log: protocolLog, name: "ProtocolPayloadReceived", "bytes=%{public}d", byteCount)
            // The reader still holds the one handoff slot, so the main thread has published the packet before this one and is not settling anything: the reader prepares on the state it published.
            let prepared = prepare(deliveries)
            os_signpost(.event, log: protocolLog, name: "ProtocolPayloadPrepared", "bytes=%{public}d", byteCount)
            let packet = InboundPacket(deliveries: deliveries, prepared: prepared, packetBytes: byteCount)
            onFramed(packet)
            handler(packet)
            return true
        case .tooLarge(let declared):
            return disconnect(message: "Protocol payload length \(declared) exceeds \(maxPayloadLength); disconnecting to avoid stream desync")
        case .needMore:
            return disconnect(message: "The framer refused a complete packet; disconnecting to avoid stream desync")
        }
    }

    /// A header no frame can have means the core wrote something that is not a frame, such as installer text on the protocol transport.
    private func unexpectedOutput(header: Data, declared: UInt32) -> Bool {
        let preview = Self.preview(of: header + peekAvailable(upTo: Self.previewByteLimit))
        return disconnect(
            .unexpectedOutput(preview: preview),
            message: "Protocol payload length \(declared) exceeds \(maxPayloadLength); the editor core wrote unexpected output \"\(preview)\"; disconnecting to avoid stream desync"
        )
    }

    private func disconnect(
        _ reason: ProtocolReaderDisconnect = .closed,
        message: String? = nil,
        readError: (any Error)? = nil
    ) -> Bool {
        // Intentional retirement can close the descriptor while the blocking read unwinds.
        let reportReadError = readError != nil && state.withLock { $0.running }
        cancelAdmission()
        onDisconnect(reason)
        if let message {
            PortLogger.report(.error, message, to: protocolLogger)
        } else if let readError, reportReadError {
            PortLogger.report(.error, "Protocol read failed", to: protocolLogger, privateDetail: readError.localizedDescription)
        }
        return false
    }
}
