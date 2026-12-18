import CMingaMacosCore
import Foundation

/// A copy of a core session's state that the reader thread settles its next packet on (#5804). It never changes: `prepare(_:)` settles on a copy of it. Take one from the session with `MingaCoreSession.fork()`, or from the packet prepared before (`MingaPreparedPacket.resultFork`).
public final class MingaCoreFork: @unchecked Sendable {
    // The Rust value behind `handle` is immutable; preparing reads it and settles on a copy.
    let handle: OpaquePointer

    init?(_ handle: OpaquePointer?) {
        guard let handle else { return nil }
        self.handle = handle
    }

    deinit {
        minga_core_fork_free(handle)
    }

    /// The token naming the state this fork holds; a session whose `token` equals it holds the same state.
    public var token: UInt64 { minga_core_fork_token(handle) }

    /// Settles one packet's deliveries ahead of time, on a copy of this state, as the session would settle them, and reads everything the main thread publishes for each step. Nothing is committed: the main thread installs the steps into the session (`MingaCoreSession.install(_:step:)`). Takes the deliveries; call it on the thread that framed them.
    public func prepare(_ deliveries: MingaInboundDeliveries) -> MingaPreparedPacket {
        guard let packet = MingaPreparedPacket(minga_core_fork_prepare(handle, deliveries.take())) else {
            preconditionFailure("minga_core_fork_prepare returned NULL")
        }
        return packet
    }
}

/// One step of a prepared packet: what settling one delivery did, the status and effects it queued, and for a frame the core applied, the editor, chrome and conversation it committed. Read on the reader thread, so the main thread only hands these on.
public struct MingaPreparedStep: Sendable {
    /// What settling the delivery did: commands outside a transaction, or a settled frame.
    public let step: MingaSettleStep
    /// The effects the step queued, in order.
    public let effects: [MingaCoreEffect]
    /// The `{:packet, 4}` statuses the step queued, in order; the shell writes them only after it has published or rejected the frame.
    public let statuses: [Data]
    /// For an applied frame, what the session holds once it installs the step; nil otherwise.
    public let editor: MingaEditorSnapshot?
    public let chrome: MingaChromeSnapshot?
    public let conversation: MingaConversationSnapshot?
}

/// One packet settled ahead of time on a fork by the reader thread (#5804). It owns the packet's deliveries, so a step the session cannot install is settled again from them the ordinary way (`MingaCoreSession.receive(_:from:)`).
public final class MingaPreparedPacket: @unchecked Sendable {
    // @unchecked: the reader thread reads everything out of the Rust value in `init`, then hands the packet through the one-slot handoff to the main thread, the only thread that uses it afterwards.
    let handle: OpaquePointer
    /// The packet's steps, in wire order.
    public let steps: [MingaPreparedStep]
    /// The state the last step left, which the reader prepares its next packet on.
    public let resultFork: MingaCoreFork

    init?(_ handle: OpaquePointer?) {
        guard let handle else { return nil }
        self.handle = handle
        let count = minga_prepared_packet_step_count(handle)
        var steps: [MingaPreparedStep] = []
        steps.reserveCapacity(count)
        for index in 0..<count {
            var raw = CMingaMacosCore.MingaSettlement()
            let step: MingaSettleStep = switch minga_prepared_packet_step(handle, index, &raw) {
            case 1: .outOfBand
            case 2: .settled(MingaFrameSettlement(raw))
            default: .exhausted
            }
            var effects: [MingaCoreEffect] = []
            var effect = CMingaMacosCore.MingaCoreEffect()
            while minga_prepared_packet_take_effect(handle, index, &effect) {
                defer { minga_core_free_effect(effect) }
                guard let converted = MingaCoreEffect(effect) else { break }
                effects.append(converted)
            }
            var statuses: [Data] = []
            var buffer = CMingaMacosCore.MingaByteBuffer()
            while minga_prepared_packet_take_outbound(handle, index, &buffer) {
                statuses.append(MingaCoreSession.copyBuffer(buffer))
                minga_core_free_bytes(buffer)
            }
            let applied = if case .settled(let settlement) = step { settlement.status == .applied } else { false }
            steps.append(MingaPreparedStep(
                step: step, effects: effects, statuses: statuses,
                editor: applied ? MingaEditorSnapshot(minga_prepared_packet_editor_snapshot(handle, index)) : nil,
                chrome: applied ? MingaChromeSnapshot(minga_prepared_packet_chrome_snapshot(handle, index)) : nil,
                conversation: applied ? MingaConversationSnapshot(minga_prepared_packet_conversation_snapshot(handle, index)) : nil
            ))
        }
        self.steps = steps
        guard let fork = MingaCoreFork(minga_prepared_packet_result_fork(handle)) else {
            minga_prepared_packet_free(handle)
            return nil
        }
        resultFork = fork
    }

    deinit {
        minga_prepared_packet_free(handle)
    }
}
