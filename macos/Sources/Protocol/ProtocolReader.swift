/// Reads `{:packet, 4}` framed messages from the editor core on a background thread.
///
/// Each message is a 4-byte big-endian length prefix followed by that many
/// bytes of payload. The payload may contain multiple concatenated commands
/// (the BEAM batches an entire render frame into one message).

import Foundation
import MingaProtocol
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

/// Reads framed protocol messages from an input file handle and dispatches them.
///
/// Defaults to stdin (BEAM is parent, spawned us). In bundle mode, the
/// BEAMProcessManager passes its end of the protocol socket instead.
package final class ProtocolReader: @unchecked Sendable {
    // @unchecked: `thread` is a mutable var, written only by start() after the `running` Mutex admits it, and never read.
    private static let defaultMaxPayloadLength = FrameResourcePolicy.default.wire.payloadBytes

    private var thread: Thread?
    /// Held so the handle stays open while the thread reads its descriptor.
    private let input: FileHandle
    /// Captured at construction, while the handle is open, because `FileHandle.fileDescriptor` raises after a close.
    /// Reads use it directly: FileHandle reads fail on a nonblocking descriptor and wait for a full count.
    private let descriptor: Int32
    private let decoder: @Sendable (Data) throws -> DecodedFrame
    private let handler: @Sendable (DecodedFrame) -> Void
    private let onDecodeFailure: @Sendable (DecodedFrameFailure) -> Void
    private let onDisconnect: @Sendable (ProtocolReaderDisconnect) -> Void
    private let acquireAdmission: @Sendable () -> Bool
    private let cancelAdmission: @Sendable () -> Void
    private let maxPayloadLength: Int
    private let running = Mutex(false)

    /// Creates a reader that decodes complete packets on its background thread.
    /// Only one immutable `DecodedFrame` is delivered for each successful packet.
    package init(
        input: FileHandle = .standardInput,
        maxPayloadLength: Int = ProtocolReader.defaultMaxPayloadLength,
        decoder: @escaping @Sendable (Data) throws -> DecodedFrame = { data in try decodeFrame(from: data) },
        handler: @escaping @Sendable (DecodedFrame) -> Void,
        onDecodeFailure: @escaping @Sendable (DecodedFrameFailure) -> Void,
        onDisconnect: @escaping @Sendable (ProtocolReaderDisconnect) -> Void,
        acquireAdmission: @escaping @Sendable () -> Bool = { true },
        cancelAdmission: @escaping @Sendable () -> Void = {}
    ) {
        self.input = input
        self.descriptor = input.fileDescriptor
        self.maxPayloadLength = maxPayloadLength
        self.decoder = decoder
        self.handler = handler
        self.onDecodeFailure = onDecodeFailure
        self.onDisconnect = onDisconnect
        self.acquireAdmission = acquireAdmission
        self.cancelAdmission = cancelAdmission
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

    /// Stop the reader. A read already waiting returns when bytes arrive or the input is shut down or closed;
    /// no read starts after this.
    package func stop() {
        running.withLock { $0 = false }
        cancelAdmission()
    }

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

    /// Returns at least one byte, or 0 at end of stream, after retirement, or when `timeout` (milliseconds, -1 for none) passes first.
    ///
    /// The descriptor may be nonblocking: on the connected-mode socket the reader and the encoder use duplicates of one open socket, so the encoder's `O_NONBLOCK` applies here too. EAGAIN waits for readability instead of failing.
    private func readAvailable(into pointer: UnsafeMutableRawPointer, count: Int, timeout: Int32) throws -> Int {
        while true {
            // Retirement shuts the transport down and then closes it; never read a descriptor number that may already be reused.
            guard running.withLock({ $0 }) else { return 0 }
            let result = Darwin.read(descriptor, pointer, count)
            if result >= 0 { return result }
            let error = errno
            switch error {
            case EINTR:
                continue
            case EAGAIN:
                var readable = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&readable, 1, timeout)
                if ready == 0 { return 0 }
                if ready < 0, errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            default:
                throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
            }
        }
    }

    /// Reads whatever follows an invalid header for the diagnostic, waiting briefly but never for a full buffer.
    private func peekAvailable(upTo limit: Int) -> Data {
        var readable = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&readable, 1, 50) == 1 else { return Data() }
        var bytes = Data(count: limit)
        let count = (try? bytes.withUnsafeMutableBytes { try readAvailable(into: $0.baseAddress!, count: limit, timeout: 0) }) ?? 0
        return bytes.prefix(count)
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
        while running.withLock({ $0 }) {
            // FileHandle returns autoreleased NSData; drain each packet so read buffers do not live until this thread exits.
            guard autoreleasepool(invoking: readPacket) else { return }
        }
    }

    private func readPacket() -> Bool {
        // Reserve the sole reader-to-main slot before reading any payload bytes.
        guard acquireAdmission() else { return false }
        let lenData: Data
        do {
            guard let header = try readExactly(4) else { return disconnect() }
            lenData = header
        } catch {
            return disconnect(readError: error)
        }

        let length = Int(lenData[0]) << 24 | Int(lenData[1]) << 16 |
                     Int(lenData[2]) << 8 | Int(lenData[3])

        guard length > 0, length <= maxPayloadLength else {
            let preview = Self.preview(of: lenData + peekAvailable(upTo: Self.previewByteLimit))
            return disconnect(
                .unexpectedOutput(preview: preview),
                message: "Protocol payload length \(length) outside valid range 1...\(maxPayloadLength); the editor core wrote unexpected output \"\(preview)\"; disconnecting to avoid stream desync"
            )
        }

        let payload: Data
        do {
            guard let body = try readExactly(length) else { return disconnect() }
            payload = body
        } catch {
            return disconnect(readError: error)
        }

        os_signpost(.event, log: protocolLog, name: "ProtocolPayloadReceived", "bytes=%{public}d", payload.count)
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
            handler(frame)
        } catch let failure as DecodedFrameFailure {
            onDecodeFailure(failure)
        } catch let error as ProtocolDecodeError {
            onDecodeFailure(DecodedFrameFailure(
                error: error.unwrappedFrameFailure,
                envelope: error.frameEnvelope
            ))
        } catch {
            onDecodeFailure(DecodedFrameFailure(error: .malformed, envelope: nil))
        }
        return true
    }

    private func disconnect(
        _ reason: ProtocolReaderDisconnect = .closed,
        message: String? = nil,
        readError: (any Error)? = nil
    ) -> Bool {
        // Intentional retirement can close the descriptor while the blocking read unwinds.
        let reportReadError = readError != nil && running.withLock { $0 }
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
