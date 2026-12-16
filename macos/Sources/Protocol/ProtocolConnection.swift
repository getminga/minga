import Darwin
import Foundation
import MingaProtocol
import MingaUI
import os

let protocolLogger = Logger(subsystem: PortLogger.subsystem, category: "Protocol")

/// Owns one protocol handle pair and every resource whose lifetime is tied to it.
///
/// `stop()` retires delivery immediately and closes the owned handles after queued writes retire. Shutting the transport down first lets the peer see EOF and exit and releases a blocked reader without waiting on the main actor, even when both handles are descriptors of one socket.
@MainActor
package final class ProtocolConnection {
    package typealias CurrentConnection = @MainActor (UInt64) -> Bool
    package typealias Consumer = @MainActor (DecodedFrameEvent, UInt64) -> Void
    package typealias Decoder = @Sendable (Data) throws -> DecodedFrame
    package typealias EncoderFactory = @MainActor (FileHandle) throws -> ProtocolEncoder

    package let connectionID: UInt64
    package let encoder: ProtocolEncoder

    /// Owned by the encoder until its disconnect completes; the read handle belongs to the reader, which closes it after its loop.
    private let writeHandle: FileHandle
    /// Captured while open, because `FileHandle.fileDescriptor` raises after a close. Stays valid until this connection closes `writeHandle`.
    private let writeDescriptor: Int32
    private let reader: ProtocolReader
    private let handoff: ProtocolEventHandoff
    private var started = false
    private var stopped = false
    private var loggingStarted = false

    package init(
        connectionID: UInt64,
        readHandle: FileHandle,
        writeHandle: FileHandle,
        resourcePolicy: FrameResourcePolicy,
        isCurrent: @escaping CurrentConnection,
        consume: @escaping Consumer,
        onTransportFailure: @escaping @MainActor @Sendable (OutboundTransportFailureReport) -> Void,
        onInputRejection: @escaping @MainActor @Sendable (OutboundInputRejection) -> Void,
        onReaderDisconnect: @escaping @MainActor @Sendable (ProtocolEncoder, UInt64, ProtocolReaderDisconnect) -> Void,
        decoder: Decoder? = nil,
        encoderFactory: EncoderFactory? = nil
    ) throws {
        self.connectionID = connectionID
        self.writeHandle = writeHandle
        self.writeDescriptor = writeHandle.fileDescriptor

        let encoder: ProtocolEncoder
        if let encoderFactory {
            encoder = try encoderFactory(writeHandle)
        } else {
            encoder = try ProtocolEncoder(
                output: writeHandle,
                onTransportFailure: onTransportFailure,
                onInputRejection: onInputRejection
            )
        }
        self.encoder = encoder

        let handoff = ProtocolEventHandoff(connectionID: connectionID) { event in
            guard isCurrent(connectionID) else { return }
            consume(event, connectionID)
        }
        self.handoff = handoff
        let decode: Decoder = decoder ?? { [resourcePolicy] data in
            try decodeFrame(from: data, policy: resourcePolicy)
        }
        reader = ProtocolReader(
            input: readHandle,
            maxPayloadLength: resourcePolicy.wire.payloadBytes,
            decoder: decode,
            handler: { frame in
                handoff.deliver(frame)
            },
            onDecodeFailure: { failure in
                handoff.deliver(failure)
            },
            onDisconnect: { reason in
                PortLogger.clearEncoder(encoder)
                MainRunLoopAction {
                    onReaderDisconnect(encoder, connectionID, reason)
                }.enqueue()
            },
            acquireAdmission: { handoff.acquireAdmission() },
            cancelAdmission: { handoff.cancel() }
        )
    }

    /// Retires the current owner before attempting construction, then reports initialization failure without reviving retired delivery.
    package static func replacing(
        _ current: ProtocolConnection?,
        connectionID: UInt64,
        readHandle: FileHandle,
        writeHandle: FileHandle,
        resourcePolicy: FrameResourcePolicy,
        invalidate: @MainActor () -> Void,
        isCurrent: @escaping CurrentConnection,
        consume: @escaping Consumer,
        onTransportFailure: @escaping @MainActor @Sendable (OutboundTransportFailureReport) -> Void,
        onInputRejection: @escaping @MainActor @Sendable (OutboundInputRejection) -> Void,
        onReaderDisconnect: @escaping @MainActor @Sendable (ProtocolEncoder, UInt64, ProtocolReaderDisconnect) -> Void,
        onInitializationFailure: @MainActor (OutboundTransportInitializationError) -> Void,
        decoder: Decoder? = nil,
        encoderFactory: EncoderFactory? = nil
    ) -> ProtocolConnection? {
        current?.stop()
        invalidate()

        do {
            return try ProtocolConnection(
                connectionID: connectionID,
                readHandle: readHandle,
                writeHandle: writeHandle,
                resourcePolicy: resourcePolicy,
                isCurrent: isCurrent,
                consume: consume,
                onTransportFailure: onTransportFailure,
                onInputRejection: onInputRejection,
                onReaderDisconnect: onReaderDisconnect,
                decoder: decoder,
                encoderFactory: encoderFactory
            )
        } catch let error as OutboundTransportInitializationError {
            onInitializationFailure(error)
            return nil
        } catch {
            onInitializationFailure(.nonBlockingSetupFailed(errorCode: EIO))
            return nil
        }
    }

    /// Starts the sole reader after the application has installed all consumers.
    package func start() {
        guard !started, !stopped else { return }
        started = true
        reader.start()
    }

    /// Installs logging only once this connection has applied a frame from a running editor.
    package func startLogging() {
        guard !loggingStarted, !stopped else { return }
        loggingStarted = true
        PortLogger.setup(encoder: encoder)
    }

    /// Retires admission, ordered delivery, outbound writes, and future reads. Idempotent and nonblocking.
    package func stop() {
        guard !stopped else { return }
        stopped = true
        PortLogger.clearEncoder(encoder)
        handoff.cancel()
        // Wakes a waiting read; the reader closes the read handle itself once it has left its loop, so its descriptor number cannot be reused under it.
        reader.stop()
        let writeHandle = writeHandle
        let writeDescriptor = writeDescriptor
        encoder.disconnect(reason: .expectedTeardown) {
            // On the connected-mode socket the read and write handles are duplicates of one socket, and the core sees end of input only when the socket shuts down, not when one duplicate closes. Shut it down through the write descriptor, which this connection still owns here. A pipe has no shutdown (ENOTSOCK); closing its write end is the end of input.
            _ = Darwin.shutdown(writeDescriptor, SHUT_RDWR)
            do {
                try writeHandle.close()
            } catch {
                PortLogger.report(.warning, "Failed to close retired protocol pipe", to: protocolLogger, privateDetail: error.localizedDescription)
            }
        }
    }

    package func waitForReaderAdmissionForTesting() {
        handoff.waitForAdmissionOwnershipForTesting()
    }

    package func waitForBlockedReaderAdmissionForTesting() {
        handoff.waitForBlockedAdmissionForTesting()
    }

    package func acquireReaderAdmissionForTesting() -> Bool {
        handoff.acquireAdmission()
    }

    package var isStoppedForTesting: Bool { stopped }

    /// True once the reader has left its loop and closed its input.
    package var isReaderClosedForTesting: Bool { reader.isClosedForTesting }
}
