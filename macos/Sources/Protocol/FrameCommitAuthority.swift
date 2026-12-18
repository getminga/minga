import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI

/// The identity of a frame Swift staged, as its `begin_frame` named it. Swift never checks it; it only lets a preview authority describe the frame it settles.
package struct StagedFrameIdentity: Sendable, Equatable {
    package let generation: UInt32
    package let frameSeq: UInt32
    package let baseFrameSeq: UInt32
}

/// Decides whether each frame commits and answers the BEAM for it. `CommandDispatcher` stages a frame with its content-only check and asks the authority to settle it, then publishes its frozen transaction only on `.applied`; it never decides a frame's identity or sends a status itself.
@MainActor
package protocol FrameCommitAuthority: AnyObject {
    /// The frame the authority last committed, or nil before the first (or after a connection was replaced).
    var committedFrame: MingaFrameIdentity? { get }
    /// Takes one packet's deliveries from the reader thread.
    func receive(_ deliveries: MingaInboundDeliveries)
    /// Settles the next waiting delivery with Swift's verdict for it.
    func step(_ input: MingaSwiftFrameInput, staged: StagedFrameIdentity?) -> MingaSettleStep
    /// Writes the statuses settled so far, in order.
    func acknowledge()
    /// The effects queued so far, in order, each delivered once.
    func takeEffects() -> [MingaCoreEffect]
    /// The chrome the last committed frame left: focus owner, search state, gutter authorship, the keyboard overlays, the status bar and the agent-workflow surfaces (tasks drawer, agent queue, agent help, surface layout and task review) the editor popups (completion with its selection, hover with its offer, signature help and the float popup) and the sidebar surfaces (the file tree with its selection, git status, the sidebar host and the Observatory) and the list drawers (diagnostics, quickfix and output, with the rows the core kept for each) and the shell chrome (notifications, the edit timeline, the project home, settings, the menu bar and the committed theme) and the extension overlays and panels. Nil when the authority has no core.
    func chromeSnapshot() -> MingaChromeSnapshot?
    /// The agent conversation the last committed frame left, taken beside `chromeSnapshot()` at the same settlement, from which `CommandDispatcher` applies the agent chat. Nil when the authority has no core.
    func conversationSnapshot() -> MingaConversationSnapshot?
    /// The editor the last committed frame left: every window with its rows, overlays, resident semantics, gutter and indent guides, and the editor chrome no window owns. The renderer reads it through `MingaWindowProjection`. Nil when the authority has no core.
    func editorSnapshot() -> MingaEditorSnapshot?
    /// A new BEAM connection replaced the old one.
    func replaceConnection()
}

/// The application's one `MingaCoreSession`: the shared Rust core decides every frame's commit and status, produces every shell effect, and runs the application quit handshake (`ApplicationQuitCoordinator`).
@MainActor
package final class EditorCoreSession: FrameCommitAuthority {
    package var session = MingaCoreSession()
    /// Writes one core-encoded status packet to the current connection.
    package var writeStatus: (Data) -> Void
    /// Frames the two validators judged differently, in order. Each is logged once; the verdict-parity test requires none.
    package private(set) var disagreements: [MingaFrameSettlement] = []

    package init(writeStatus: @escaping (Data) -> Void = { _ in }) {
        self.writeStatus = writeStatus
    }

    package var committedFrame: MingaFrameIdentity? { session.frameIdentity }

    package func receive(_ deliveries: MingaInboundDeliveries) {
        session.receive(deliveries)
    }

    package func step(_ input: MingaSwiftFrameInput, staged: StagedFrameIdentity?) -> MingaSettleStep {
        let step = session.settleStep(input)
        if case .settled(let settlement) = step, settlement.disagreement {
            disagreements.append(settlement)
            PortLogger.error(Self.disagreementMessage(settlement))
        }
        return step
    }

    package func acknowledge() {
        while let packet = session.takeOutbound() {
            writeStatus(packet)
        }
    }

    package func takeEffects() -> [MingaCoreEffect] {
        session.drainEffects()
    }

    package func chromeSnapshot() -> MingaChromeSnapshot? {
        session.chromeSnapshot()
    }

    package func conversationSnapshot() -> MingaConversationSnapshot? {
        session.conversationSnapshot()
    }

    package func editorSnapshot() -> MingaEditorSnapshot? {
        session.editorSnapshot()
    }

    package func replaceConnection() {
        session.replaceConnection()
    }

    /// The one log line for a frame the two validators judged differently; the core rejected it.
    package static func disagreementMessage(_ settlement: MingaFrameSettlement) -> String {
        "Frame validators disagree on frame \(settlement.frameSeq) of generation \(settlement.generation): "
            + "core \(verdictName(settlement.coreVerdict)), Swift \(verdictName(settlement.swiftVerdict)); the frame is rejected"
    }

    private static func verdictName(_ verdict: UInt8?) -> String {
        switch verdict {
        case nil: "no verdict"
        case 0: "accepted"
        case let reason?: "rejected (\(GeneratedProtocol.FrameRejectionReason(rawValue: reason).map { "\($0)" } ?? "reason \(reason)"))"
        }
    }
}

/// Settles hand-built frames for previews and tests that have no BEAM and no packet bytes: it publishes whatever Swift's content check accepts and sends nothing. It never stands in for the core on a live connection, where `EditorCoreSession` is the only authority.
@MainActor
package final class LocalPreviewFrameAuthority: FrameCommitAuthority {
    package private(set) var committedFrame: MingaFrameIdentity?

    package init() {}

    package func receive(_ deliveries: MingaInboundDeliveries) {}

    package func step(_ input: MingaSwiftFrameInput, staged: StagedFrameIdentity?) -> MingaSettleStep {
        guard case .staged(_, _, let refusal) = input, let staged else { return .exhausted }
        let lastApplied = committedFrame?.frameSeq ?? 0
        let status: MingaSettledStatus
        if let refusal {
            let terminal = refusal == GeneratedProtocol.FrameRejectionReason.resourcePolicy.rawValue
            // As the core does, a reference miss only Swift found is a retryable decode failure; a targeted miss needs the core's own verdict.
            let reason = refusal == GeneratedProtocol.FrameRejectionReason.missingWindowReference.rawValue
                ? GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue
                : refusal
            status = .rejected(
                reason: reason,
                disposition: terminal
                    ? GeneratedProtocol.FrameRejectionDisposition.terminalFrontendFailure.rawValue
                    : GeneratedProtocol.FrameRejectionDisposition.retryableRecovery.rawValue
            )
        } else {
            status = .applied
            committedFrame = MingaFrameIdentity(generation: staged.generation, frameSeq: staged.frameSeq)
        }
        return .settled(MingaFrameSettlement(
            status: status, paired: true, generation: staged.generation, frameSeq: staged.frameSeq,
            baseFrameSeq: staged.baseFrameSeq, lastAppliedFrameSeq: lastApplied,
            swiftVerdict: refusal ?? 0
        ))
    }

    package func acknowledge() {}

    package func takeEffects() -> [MingaCoreEffect] { [] }

    /// A preview has no core, so it has no focus owner, search state or authorship.
    package func chromeSnapshot() -> MingaChromeSnapshot? { nil }

    /// A preview has no core, so it has no committed agent chat.
    package func conversationSnapshot() -> MingaConversationSnapshot? { nil }

    /// A preview has no core, so it commits no editor.
    package func editorSnapshot() -> MingaEditorSnapshot? { nil }

    package func replaceConnection() {
        committedFrame = nil
    }
}

/// Frames recorded packet payloads through the core's framer, for replays (Storyboard, transcript and parity tests) that hold packets rather than a byte stream. Each payload becomes the same `InboundPacket` the reader thread would deliver.
package final class RecordedPacketFramer {
    private let framer: MingaInboundFramer
    private let policy: FrameResourcePolicy

    package init(policy: FrameResourcePolicy = .default) {
        self.policy = policy
        framer = MingaInboundFramer(maxPacketBytes: Int(UInt32.max))
    }

    /// The packet `payload` frames to, with Swift's decode of it.
    package func packet(_ payload: Data) -> InboundPacket {
        var prefixed = Data(capacity: payload.count + 4)
        let length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: length) { prefixed.append(contentsOf: $0) }
        prefixed.append(payload)
        prefixed.withUnsafeBytes { framer.push($0) }
        guard case .packet(let framed, let deliveries) = framer.next() else {
            preconditionFailure("a whole recorded packet did not frame")
        }
        let decoded: DecodedFrameEvent
        do {
            decoded = .frame(try decodeFrame(from: framed, policy: policy))
        } catch let error as ProtocolDecodeError {
            decoded = .failure(DecodedFrameFailure(error: error.unwrappedFrameFailure, envelope: error.frameEnvelope))
        } catch {
            decoded = .failure(DecodedFrameFailure(error: .malformed, envelope: nil))
        }
        return InboundPacket(deliveries: deliveries, decoded: decoded)
    }
}
