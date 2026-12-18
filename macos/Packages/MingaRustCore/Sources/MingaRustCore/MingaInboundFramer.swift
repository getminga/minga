import CMingaMacosCore
import Foundation

/// The reader thread's framer for one BEAM connection: it splits the `{:packet, 4}` stream and decodes each packet into the deliveries `MingaCoreSession` settles.
///
/// Confine one framer to one thread. A new connection gets a new framer, so nothing framed for the old one survives.
public final class MingaInboundFramer: @unchecked Sendable {
    // @unchecked: the handle is used only by the one reader thread that owns this framer.
    private let handle: OpaquePointer

    /// What the next complete packet, if any, is.
    public enum Next {
        /// More bytes are needed.
        case needMore
        /// One packet: its payload for the Swift staging decoder and its deliveries for the core.
        case packet(payload: Data, deliveries: MingaInboundDeliveries)
        /// The length prefix named more than the limit; the stream cannot be followed and the connection must end.
        case tooLarge(declaredLength: UInt32)
    }

    /// Creates a framer refusing packets longer than `maxPacketBytes` (capped at the wire maximum).
    public init(maxPacketBytes: Int) {
        guard let created = minga_framer_new(max(0, maxPacketBytes)) else {
            preconditionFailure("minga_framer_new returned NULL")
        }
        handle = created
    }

    /// Creates a framer whose open transactions may grow only to `limits`. Tests use it to hold the framer and Swift's staging to the same limits.
    public init(maxPacketBytes: Int, limits: MingaTransactionLimits) {
        var raw = limits.raw
        guard let created = minga_framer_new_with_limits(max(0, maxPacketBytes), &raw) else {
            preconditionFailure("minga_framer_new_with_limits returned NULL")
        }
        handle = created
    }

    deinit {
        minga_framer_free(handle)
    }

    /// Appends bytes read from the BEAM.
    public func push(_ bytes: UnsafeRawBufferPointer) {
        _ = minga_framer_push(handle, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count)
    }

    /// Takes the next complete packet.
    public func next() -> Next {
        var payload: UnsafePointer<UInt8>?
        var payloadLength = 0
        var deliveries: OpaquePointer?
        var declared: UInt32 = 0
        switch minga_framer_next_packet(handle, &payload, &payloadLength, &deliveries, &declared) {
        case 1:
            let data = payloadLength > 0 && payload != nil ? Data(bytes: payload!, count: payloadLength) : Data()
            return .packet(payload: data, deliveries: MingaInboundDeliveries(deliveries))
        case 2:
            return .tooLarge(declaredLength: declared)
        default:
            return .needMore
        }
    }
}

/// The deliveries the Rust framer decoded from one packet. They cross from the reader thread to the main thread with the Swift decode of the same packet, and `MingaCoreSession.receive(_:)` takes them; deliveries never received are freed with this value.
public final class MingaInboundDeliveries: @unchecked Sendable {
    // @unchecked: ownership moves once, from the reader thread through the one-slot handoff to the main thread.
    private var handle: OpaquePointer?

    init(_ handle: OpaquePointer?) {
        self.handle = handle
    }

    deinit {
        minga_deliveries_free(handle)
    }

    /// Hands ownership to the caller; later calls return nil.
    func take() -> OpaquePointer? {
        defer { handle = nil }
        return handle
    }
}

/// What the Swift staging check says about the frame a settlement is for.
public enum MingaSwiftFrameInput: Sendable, Equatable {
    /// Swift staged the frame (`generation`, `frameSeq`); `refusal` is nil when its content check passed, otherwise the `FrameRejectionReason` wire byte.
    case staged(generation: UInt32, frameSeq: UInt32, refusal: UInt8?)
    /// Swift staged nothing for the rest of the packet, for this `FrameRejectionReason` wire byte.
    case unstaged(reason: UInt8)
    /// No Swift check: the core settles alone.
    case coreOnly
}

/// The status the core sent for one settled frame.
public enum MingaSettledStatus: Sendable, Equatable {
    /// No status: a frame from an older generation, or a decode failure outside any transaction.
    case dropped
    case applied
    case rejected(reason: UInt8, disposition: UInt8)
    case windowRefMiss(windowID: UInt16)
}

/// One frame or failed transaction the core settled.
public struct MingaFrameSettlement: Sendable, Equatable {
    public let status: MingaSettledStatus
    /// The settlement is for the frame Swift staged, which Swift publishes only when `status` is `.applied`.
    public let paired: Bool
    public let generation: UInt32
    public let frameSeq: UInt32
    public let baseFrameSeq: UInt32
    public let lastAppliedFrameSeq: UInt32
    /// The core's content verdict: nil when the frame's identity decided it, 0 accepted, otherwise a reason byte.
    public let coreVerdict: UInt8?
    /// Swift's verdict, when it had one: 0 accepted, otherwise a reason byte.
    public let swiftVerdict: UInt8?
    /// Swift refused, other than under its resource policy, a frame whose content the core accepted; the frame was rejected.
    public let disagreement: Bool
    /// The `presentation_target` the settled frame sent, whether or not it committed; nil for a failed transaction, whose commands the core could not read.
    public let presentationTarget: MingaEditorChrome.PresentationTarget?

    public init(
        status: MingaSettledStatus, paired: Bool, generation: UInt32, frameSeq: UInt32,
        baseFrameSeq: UInt32, lastAppliedFrameSeq: UInt32,
        coreVerdict: UInt8? = nil, swiftVerdict: UInt8? = nil, disagreement: Bool = false,
        presentationTarget: MingaEditorChrome.PresentationTarget? = nil
    ) {
        self.status = status
        self.paired = paired
        self.generation = generation
        self.frameSeq = frameSeq
        self.baseFrameSeq = baseFrameSeq
        self.lastAppliedFrameSeq = lastAppliedFrameSeq
        self.coreVerdict = coreVerdict
        self.swiftVerdict = swiftVerdict
        self.disagreement = disagreement
        self.presentationTarget = presentationTarget
    }

    init(_ raw: CMingaMacosCore.MingaSettlement) {
        let status: MingaSettledStatus
        switch raw.status {
        case 1: status = .applied
        case 2: status = .rejected(reason: raw.reason, disposition: raw.disposition)
        case 3: status = .windowRefMiss(windowID: raw.window_id)
        default: status = .dropped
        }
        self.init(
            status: status,
            paired: raw.paired,
            generation: raw.generation,
            frameSeq: raw.frame_seq,
            baseFrameSeq: raw.base_frame_seq,
            lastAppliedFrameSeq: raw.last_applied_frame_seq,
            coreVerdict: raw.has_core_verdict ? raw.core_verdict : nil,
            swiftVerdict: raw.has_swift_verdict ? raw.swift_verdict : nil,
            disagreement: raw.disagreement,
            presentationTarget: raw.has_presentation_target
                ? MingaEditorChrome.PresentationTarget(
                    token: raw.presentation_target_token, windowID: raw.presentation_target_window_id,
                    revision: raw.presentation_target_revision, focusRequired: raw.presentation_target_focus_required
                )
                : nil
        )
    }
}

/// What one `MingaCoreSession.settleStep(_:)` did.
public enum MingaSettleStep: Sendable, Equatable {
    /// Nothing is waiting.
    case exhausted
    /// Commands outside a transaction ran; drain their effects.
    case outOfBand
    case settled(MingaFrameSettlement)
    /// The next waiting frame is newer than the one Swift staged: the core abandoned Swift's frame earlier and has nothing for it. Nothing was consumed.
    case unmatched
}

/// The ceilings an open transaction may grow to while the framer retains it: the commands and text Swift's staging counted, the frame byte limit macOS advertises, and the structural dimensions of `FrameResourceWeight`.
public struct MingaTransactionLimits: Sendable, Equatable {
    public var commands: Int
    public var stagedBytes: Int
    public var wireBytes: Int
    public var structural: MingaStructuralWeight

    public init(commands: Int, stagedBytes: Int, wireBytes: Int, structural: MingaStructuralWeight) {
        self.commands = commands
        self.stagedBytes = stagedBytes
        self.wireBytes = wireBytes
        self.structural = structural
    }

    /// The limits every production framer uses.
    public static var production: MingaTransactionLimits {
        var raw = CMingaMacosCore.MingaTransactionLimits()
        minga_transaction_limits_default(&raw)
        return MingaTransactionLimits(
            commands: Int(raw.commands), stagedBytes: Int(raw.staged_bytes), wireBytes: Int(raw.wire_bytes),
            structural: MingaStructuralWeight(
                rows: Int(raw.rows), spans: Int(raw.spans), overlays: Int(raw.overlays),
                spliceEntries: Int(raw.splice_entries), locatorEntries: Int(raw.locator_entries)
            )
        )
    }

    var raw: CMingaMacosCore.MingaTransactionLimits {
        CMingaMacosCore.MingaTransactionLimits(
            commands: UInt64(commands), staged_bytes: UInt64(stagedBytes), wire_bytes: UInt64(wireBytes),
            rows: UInt64(structural.rows), spans: UInt64(structural.spans), overlays: UInt64(structural.overlays),
            splice_entries: UInt64(structural.spliceEntries), locator_entries: UInt64(structural.locatorEntries)
        )
    }
}

/// The structural dimensions of `FrameResourceWeight` that the framer charges as it retains a transaction.
public struct MingaStructuralWeight: Sendable, Equatable {
    public var rows: Int
    public var spans: Int
    public var overlays: Int
    public var spliceEntries: Int
    public var locatorEntries: Int

    public init(rows: Int, spans: Int, overlays: Int, spliceEntries: Int, locatorEntries: Int) {
        self.rows = rows
        self.spans = spans
        self.overlays = overlays
        self.spliceEntries = spliceEntries
        self.locatorEntries = locatorEntries
    }

    /// Test seam: the core's structural weight of every command in one packet payload, or nil when the payload does not decode.
    public static func of(payload: Data) -> MingaStructuralWeight? {
        var raw = CMingaMacosCore.MingaStructuralWeight()
        let decoded = payload.withUnsafeBytes { bytes in
            minga_structural_weight(bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count, &raw)
        }
        guard decoded else { return nil }
        return MingaStructuralWeight(
            rows: Int(raw.rows), spans: Int(raw.spans), overlays: Int(raw.overlays),
            spliceEntries: Int(raw.splice_entries), locatorEntries: Int(raw.locator_entries)
        )
    }
}
