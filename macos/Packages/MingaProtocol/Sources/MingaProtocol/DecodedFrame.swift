/// Immutable values and deterministic metrics produced by one packet decode.

import Foundation

public struct DecodedCommand: Sendable {
    public let command: RenderCommand
    public let opcode: UInt8
    public let resourceWeight: FrameResourceWeight

    public init(command: RenderCommand, opcode: UInt8, resourceWeight: FrameResourceWeight) {
        self.command = command
        self.opcode = opcode
        self.resourceWeight = resourceWeight
    }
}

struct DecoderOwnedMetrics {
    private(set) var bytesCopied = 0
    private(set) var allocations = 0

    /// Records owned values that the decoder publishes beyond the packet lifetime.
    /// Packet views and scalar enum payloads do not allocate owned byte storage.
    mutating func record(_ value: Any) {
        if let string = value as? String {
            bytesCopied += string.utf8.count
            allocations += 1
            return
        }
        if let data = value as? Data {
            bytesCopied += data.count
            if !data.isEmpty { allocations += 1 }
            return
        }

        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .collection, .dictionary, .set:
            if !mirror.children.isEmpty { allocations += 1 }
        default:
            break
        }
        for child in mirror.children {
            record(child.value)
        }
    }

    mutating func recordFrameCommandStorage(count: Int) {
        if count > 0 { allocations += 1 }
    }
}

public struct FrameDecodeMetrics: Sendable, Equatable {
    public let packetBytes: Int
    /// Owned-byte count, or `-1` when deep Release-harness accounting is disabled.
    public let bytesCopied: Int
    /// Owned-allocation count, or `-1` when deep Release-harness accounting is disabled.
    public let allocations: Int
    public let decodeDuration: Duration
    public let actorHopCount: Int

    public init(
        packetBytes: Int,
        bytesCopied: Int,
        allocations: Int,
        decodeDuration: Duration,
        actorHopCount: Int
    ) {
        self.packetBytes = packetBytes
        self.bytesCopied = bytesCopied
        self.allocations = allocations
        self.decodeDuration = decodeDuration
        self.actorHopCount = actorHopCount
    }

    public func recordingActorHop() -> FrameDecodeMetrics {
        FrameDecodeMetrics(
            packetBytes: packetBytes,
            bytesCopied: bytesCopied,
            allocations: allocations,
            decodeDuration: decodeDuration,
            actorHopCount: actorHopCount + 1
        )
    }
}

/// A fully validated packet. No command is observable until this value exists.
/// The main-actor dispatcher consumes the whole value and compiles its commands
/// directly into a `PreparedFrameTransactionBuilder`; it never stores packet views
/// or publishes commands individually.
/// Correlation recovered from a valid leading begin-frame command.
public struct FrameEnvelope: Sendable, Equatable {
    public let generation: UInt32
    public let frameSeq: UInt32
    public let baseFrameSeq: UInt32

    public init(generation: UInt32, frameSeq: UInt32, baseFrameSeq: UInt32) {
        self.generation = generation
        self.frameSeq = frameSeq
        self.baseFrameSeq = baseFrameSeq
    }
}

/// A fully decoded failure. A trustworthy leading frame envelope lets the dispatcher
/// emit the matching typed rejection without publishing partially decoded commands.
public struct DecodedFrameFailure: Error, Sendable {
    public let error: ProtocolDecodeError
    public let envelope: FrameEnvelope?

    public init(error: ProtocolDecodeError, envelope: FrameEnvelope?) {
        self.error = error
        self.envelope = envelope
    }
}

public enum DecodedFrameEvent: Sendable {
    case frame(DecodedFrame)
    case failure(DecodedFrameFailure)
}

public struct DecodedFrame: Sendable {
    public let commands: [DecodedCommand]
    public let envelope: FrameEnvelope?
    public let resourceWeight: FrameResourceWeight
    public let metrics: FrameDecodeMetrics

    public init(
        commands: [DecodedCommand], envelope: FrameEnvelope? = nil,
        resourceWeight: FrameResourceWeight = .init(), metrics: FrameDecodeMetrics
    ) {
        self.commands = commands
        self.envelope = envelope
        self.resourceWeight = resourceWeight
        self.metrics = metrics
    }

    public func recordingActorHop() -> DecodedFrame {
        DecodedFrame(
            commands: commands,
            envelope: envelope,
            resourceWeight: resourceWeight,
            metrics: metrics.recordingActorHop()
        )
    }
}
