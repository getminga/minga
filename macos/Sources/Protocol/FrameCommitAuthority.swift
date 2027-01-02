import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI
import Observation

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
        guard let context = session.chromeSnapshot().sidebarContext else {
            sidebarGeometry.commit(nil, write: writeStatus)
            return
        }
        // A layout epoch identifies the reservation topology. No need to
        // project editor-wide chrome from every sidebar-only or cursor frame.
        guard sidebarGeometry.context?.token != context.token || sidebarGeometry.context?.epoch != context.epoch else {
            return
        }
        let verticals = session.editorSnapshot().editorChrome.splitSeparators?.verticals ?? []
        let dividerCount = SidebarGeometry.simultaneousVerticalDividers(
            verticals.lazy.map { (startRow: $0.startRow, endRow: $0.endRow) }
        )
        sidebarGeometry.commit(
            SidebarLayoutContext(token: context.token, epoch: context.epoch, verticalDividerCount: dividerCount),
            write: writeStatus
        )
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
        sidebarGeometry?.commit(nil, write: writeStatus)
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
@Observable
package final class SidebarGeometry {
    package private(set) var context: SidebarLayoutContext?
    package var cellWidth: CGFloat = 8
    private var sequence: UInt64 = 0
    private var previous: UInt8?
    private var write: ((Data) -> Void)?

    package init() {}

    package func commit(_ next: SidebarLayoutContext?, write: @escaping (Data) -> Void) {
        guard context != next else { return }
        sequence = 0
        previous = nil
        self.write = next == nil ? nil : write
        context = next
    }

    package func observe(_ sample: SidebarCapacitySample) {
        guard sample.context == context, let write, previous != sample.slots else { return }
        sequence += 1
        let observation = MingaOutboundMessage(
            opcode: OP_SIDEBAR_CAPACITY,
            u8s: [sample.slots],
            u64s: [sample.context.token, sample.context.epoch, sequence]
        )
        guard let packet = MingaOutboundEncoder.encode(observation) else { return }
        previous = sample.slots
        write(packet)
    }

    /// Only simultaneous vertical dividers cost horizontal space. End rows are
    /// inclusive, so remove each divider just before counting the following row.
    package static func simultaneousVerticalDividers(
        _ spans: some Collection<(startRow: UInt16, endRow: UInt16)>
    ) -> Int {
        var edges: [(row: Int, change: Int)] = []
        if let first = spans.first, spans.dropFirst().isEmpty { return first.startRow <= first.endRow ? 1 : 0 }
        edges.reserveCapacity(2 * spans.count)
        for span in spans where span.startRow <= span.endRow {
            edges.append((Int(span.startRow), 1))
            edges.append((Int(span.endRow) + 1, -1))
        }
        edges.sort { ($0.row, $0.change) < ($1.row, $1.change) }
        var active = 0
        var peak = 0
        for edge in edges {
            active += edge.change
            peak = max(peak, active)
        }
        return peak
    }
}
