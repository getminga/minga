import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI

/// Decides whether each frame commits and answers the BEAM for it. `CommandDispatcher` hands it each packet's deliveries and settles them one at a time, then publishes what the authority committed only on `.applied`; it never decides a frame, checks its content or sends a status itself.
@MainActor
package protocol FrameCommitAuthority: AnyObject {
    /// The frame the authority last committed, or nil before the first (or after a connection was replaced).
    var committedFrame: MingaFrameIdentity? { get }
    /// Takes one packet's deliveries from the reader thread.
    func receive(_ deliveries: MingaInboundDeliveries)
    /// Settles the next waiting delivery.
    func step() -> MingaSettleStep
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
    /// A copy of the core's current state for the reader thread to prepare the next packet on (`FramePreparer`), or nil for an authority that settles only on the main thread.
    func fork() -> MingaCoreFork?
    /// Installs step `step` of a packet the reader thread prepared: the core takes the state the step left, only while its own state is the one the step was settled on. Returns whether it did; a refused step changes nothing.
    func install(_ packet: MingaPreparedPacket, step: Int) -> Bool
    /// Takes a prepared packet's deliveries from step `step` on, to settle the ordinary way with `step()`.
    func receive(_ packet: MingaPreparedPacket, from step: Int)
    /// Writes the statuses an installed step settled, in order, as `acknowledge()` writes the core's.
    func write(_ statuses: [Data])
}

/// The application's one `MingaCoreSession`: the shared Rust core decides every frame's commit and status, produces every shell effect, and runs the application quit handshake (`ApplicationQuitCoordinator`).
@MainActor
package final class EditorCoreSession: FrameCommitAuthority {
    package var session = MingaCoreSession()
    /// Writes one core-encoded status packet to the current connection.
    package var writeStatus: (Data) -> Void
    package var sidebarGeometry: SidebarGeometry?

    private func publishSidebarContext() {
        guard let sidebarGeometry else { return }
        let context = session.chromeSnapshot().sidebarContext
        guard sidebarGeometry.token != context?.token || sidebarGeometry.epoch != context?.epoch else { return }
        let splits = session.editorSnapshot().editorChrome.splitSeparators?.verticals.count ?? 0
        sidebarGeometry.commit(context, splits: splits, write: writeStatus)
    }

    package init(writeStatus: @escaping (Data) -> Void = { _ in }) {
        self.writeStatus = writeStatus
    }

    package var committedFrame: MingaFrameIdentity? { session.frameIdentity }

    package func receive(_ deliveries: MingaInboundDeliveries) {
        session.receive(deliveries)
    }

    package func step() -> MingaSettleStep {
        session.settleStep()
    }

    package func acknowledge() {
        while let packet = session.takeOutbound() {
            writeStatus(packet)
        }
        publishSidebarContext()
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
        sidebarGeometry?.commit(nil, splits: 0, write: writeStatus)
    }

    package func fork() -> MingaCoreFork? {
        session.fork()
    }

    package func install(_ packet: MingaPreparedPacket, step: Int) -> Bool {
        session.install(packet, step: step)
    }

    package func receive(_ packet: MingaPreparedPacket, from step: Int) {
        session.receive(packet, from: step)
    }

    package func write(_ statuses: [Data]) {
        for status in statuses { writeStatus(status) }
        publishSidebarContext()
    }
}

/// Frames recorded packet payloads through the core's framer, for replays (Storyboard, transcript and parity tests) that hold packets rather than a byte stream. Each payload becomes the same `InboundPacket` the reader thread would deliver.
package final class RecordedPacketFramer {
    private let framer: MingaInboundFramer

    package init() {
        framer = MingaInboundFramer(maxPacketBytes: Int(UInt32.max))
    }

    /// The packet `payload` frames to: the core's deliveries for it.
    package func packet(_ payload: Data) -> InboundPacket {
        var prefixed = Data(capacity: payload.count + 4)
        let length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: length) { prefixed.append(contentsOf: $0) }
        prefixed.append(payload)
        prefixed.withUnsafeBytes { framer.push($0) }
        guard case .packet(let byteCount, let deliveries) = framer.next() else {
            preconditionFailure("a whole recorded packet did not frame")
        }
        return InboundPacket(deliveries: deliveries, packetBytes: byteCount)
    }

    /// The transaction the framed packets left open, waiting for its `commit_frame`, or nil when every frame they began has ended.
    package var openTransaction: MingaFrameIdentity? { framer.openTransaction }
}

/// Window geometry, independent of the post-chrome editor grid. Both delivery paths
/// install a new context only after writing the corresponding frame status.
@MainActor
package final class SidebarGeometry {
    fileprivate private(set) var token: UInt64?
    fileprivate private(set) var epoch: UInt64?
    private var sequence: UInt64 = 0
    private var previous: UInt8?
    private var reservation: CGFloat = 0
    private var write: ((Data) -> Void)?
    package var width: CGFloat = 0 { didSet { measure() } }

    package init() {}

    fileprivate func commit(_ context: (token: UInt64, epoch: UInt64)?, splits: Int, write: @escaping (Data) -> Void) {
        token = context?.token
        epoch = context?.epoch
        sequence = 0
        previous = nil
        reservation = CGFloat(splits) * (SidebarSizing.contentMinWidth + 1)
        self.write = write
        measure()
    }

    private func measure() {
        guard let token, let epoch, let write, width > 0, width.isFinite else { return }
        let room = max(0, width - reservation - SidebarSizing.contentMinWidth)
        let slots = UInt8(min(2, floor(room / SidebarSizing.narrowMinWidth)))
        guard previous != slots else { return }
        sequence += 1
        let observation = MingaOutboundMessage(opcode: OP_SIDEBAR_CAPACITY, u8s: [slots], u64s: [token, epoch, sequence])
        guard let packet = MingaOutboundEncoder.encode(observation) else { return }
        previous = slots
        write(packet)
    }
}
