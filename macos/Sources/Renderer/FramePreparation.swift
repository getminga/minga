/// Preparing each committed frame on the protocol reader thread, so the main thread only installs and assigns (#5804).
///
/// After the reader frames a packet, `FramePreparer.prepare(_:)` settles its deliveries with the shared Rust core on a fork of the state the main thread last published (`MingaCoreFork`), and builds everything the dispatcher publishes for each frame the core applied: the editor panes, the chrome surfaces each frame changed, the agent chat and transcripts, the theme and the status bar. It hands the main thread a `PreparedPacket` on the one-slot handoff. Nothing is committed on the reader: the core's state and Swift's presentation change only when the main thread installs a prepared step, in the same turn as it publishes it, writes its status and runs its effects (`CommandDispatcher.dispatch(_:)`).
///
/// The one-slot handoff releases the reader only after the main thread has consumed the packet before, so the reader always prepares on the state the main thread last published. The main thread still checks: it installs a step only when the core's state is the one the step was settled on and its published presentation is the one the step was prepared after. Anything else, which would mean the core or the presentation changed outside a packet, settles the rest of the packet the ordinary way and counts the fallback.

import Foundation
import MingaProtocol
import MingaRustCore
import MingaUI
import Synchronization

/// What preparing a frame reads from the frame published before it: Swift's presentation of the committed editor, chrome, conversation, task review and transcripts. The dispatcher holds the one it last published, and the preparer the one it last prepared; both are only ever replaced whole.
struct PresentationBase: Sendable {
    /// Names this presentation. A prepared publication installs only on the presentation it was prepared after.
    let id: UInt64
    let editor: CommittedEditorPanes?
    let chrome: MingaChromeSnapshot?
    let conversation: MingaConversationSnapshot?
    let taskReview: Wire.TaskReviewDocument?
    let mainTranscript: CoreTranscriptProjection
    let peekTranscript: CoreTranscriptProjection
    /// The rows the diagnostics and quickfix drawers hold, kept when a frame sends a drawer with the very rows the chrome before it held.
    let diagnosticsRows: [Wire.StructuredListRow]
    let quickfixRows: [Wire.StructuredListRow]

    private static let nextID = Atomic<UInt64>(1)

    nonisolated static func newID() -> UInt64 {
        nextID.wrappingAdd(1, ordering: .relaxed).oldValue
    }

    /// The presentation before any frame on a connection.
    nonisolated static func initial() -> PresentationBase {
        PresentationBase(
            id: newID(), editor: nil, chrome: nil, conversation: nil, taskReview: nil,
            mainTranscript: .initial(.main), peekTranscript: .initial(.peek),
            diagnosticsRows: Wire.StructuredList.hidden(surface: .diagnostics).rows,
            quickfixRows: Wire.StructuredList.hidden(surface: .quickfix).rows
        )
    }
}

/// Everything the dispatcher publishes for one frame the core applied, built by nonisolated code from the core's snapshots and the presentation before it alone. The main thread only assigns these values.
struct PreparedPublication: Sendable {
    let settlement: MingaFrameSettlement
    /// The presentation this one was prepared after.
    let baseID: UInt64
    /// The presentation once this one is published.
    let result: PresentationBase
    let transaction: PreparedFrameTransaction
    /// The panes the editor draws after this frame: the ones the frame changed, the committed ones republished for a frame that changed only a core surface drawn in the editor, or nil when the editor keeps the committed panes.
    let panes: CommittedEditorPanes?
    let republished: Bool
    /// The chrome surfaces the frame changed; nil for an authority with no core chrome.
    let chrome: PreparedChrome?
    /// Each transcript the frame changed; nil when it changed neither.
    let mainTranscript: CoreTranscriptProjection?
    let peekTranscript: CoreTranscriptProjection?
    /// The agent chat when the frame sent it: the visible chat, or nil to hide it. Nil outside when the frame did not send one.
    let agentChat: AgentChatProjection??
    /// Why an open task review is not shown, for the log.
    let taskReviewWarning: String?

    /// Prepares the publication of the frame the core applied in `settlement`, from what the core committed with it and the presentation `base` the dispatcher published before it.
    nonisolated static func prepare(
        settlement: MingaFrameSettlement, editor: MingaEditorSnapshot?, chrome: MingaChromeSnapshot?,
        conversation: MingaConversationSnapshot?, after base: PresentationBase
    ) -> PreparedPublication {
        var transaction = PreparedFrameTransaction(
            frameSeq: settlement.frameSeq, baseFrameSeq: settlement.baseFrameSeq, generation: settlement.generation
        ).committing(editor: editor, prior: base.editor)
        // A theme the frame sent, which the core checked and committed, repaints everything.
        if let chrome, !chrome.hasSameTheme(as: base.chrome), let slots = PreparedThemeUpdate.projectedSlots(from: chrome) {
            transaction = transaction.withTheme(slots)
        }
        // The task review document is built once per review command: a frame that sent no review keeps the committed document, and a metadata update merged onto the committed nodes reuses their index.
        var taskReview = base.taskReview
        var taskReviewWarning: String?
        if let chrome, !chrome.hasSameTaskReview(as: base.chrome) {
            let previous = chrome.hasSameTaskReviewNodes(as: base.chrome) ? base.taskReview : nil
            let projection = Wire.TaskReviewDocument.projected(from: chrome, reusing: previous)
            taskReview = projection.document
            taskReviewWarning = projection.unshown
        }
        transaction = transaction.withChrome(chrome, review: chrome == nil ? nil : taskReview)
        // A frame that changed none of the panes but a core-owned surface drawn in the editor publishes the committed panes again, so the task review's nodes appear with their window's content in this frame.
        var panes = transaction.editorSnapshot
        var republished = false
        if panes == nil, let chrome, PreparedChrome.changesCoreEditorSurface(chrome, after: base.chrome), let prior = base.editor {
            panes = prior.republished(generation: settlement.generation, frameSeq: settlement.frameSeq)
                .withChrome(chrome, review: taskReview)
            republished = true
        }
        let mainTranscript = conversation.flatMap { CoreTranscriptProjection.prepare($0, after: base.mainTranscript) }
        let peekTranscript = conversation.flatMap { CoreTranscriptProjection.prepare($0, after: base.peekTranscript) }
        let agentChat: AgentChatProjection?? = conversation.flatMap { conversation in
            conversation.hasSameChat(as: base.conversation) ? nil : .some(AgentChatProjection.projected(from: conversation, chrome: chrome))
        }
        let preparedChrome = chrome.map { PreparedChrome.prepare($0, after: base) }
        let result = PresentationBase(
            id: PresentationBase.newID(), editor: panes ?? base.editor, chrome: chrome ?? base.chrome,
            conversation: conversation ?? base.conversation, taskReview: taskReview,
            mainTranscript: mainTranscript ?? base.mainTranscript, peekTranscript: peekTranscript ?? base.peekTranscript,
            diagnosticsRows: preparedChrome?.diagnosticsDrawer.map { $0?.rows ?? Wire.StructuredList.hidden(surface: .diagnostics).rows } ?? base.diagnosticsRows,
            quickfixRows: preparedChrome?.quickfixDrawer.map { $0?.rows ?? Wire.StructuredList.hidden(surface: .quickfix).rows } ?? base.quickfixRows
        )
        return PreparedPublication(
            settlement: settlement, baseID: base.id, result: result, transaction: transaction, panes: panes,
            republished: republished, chrome: preparedChrome, mainTranscript: mainTranscript,
            peekTranscript: peekTranscript, agentChat: agentChat, taskReviewWarning: taskReviewWarning
        )
    }
}

/// One packet the reader thread settled ahead of time and prepared: the core's steps, and the publication of each frame the core applied.
package struct PreparedPacket: Sendable {
    let core: MingaPreparedPacket
    /// One per core step, in wire order: the publication of an applied frame, nil for any other step.
    let publications: [PreparedPublication?]
}

/// Prepares each packet on the reader thread, on the state the dispatcher last published (see the file's documentation). It keeps the fork and presentation it prepared the last packet into, which are the ones the dispatcher publishes when it installs that packet; the dispatcher replaces both (`resync`) whenever it publishes anything else: on the ordinary path, and on a new connection.
package final class FramePreparer: Sendable {
    private struct Base {
        /// Changes on every resync, so a preparation that started before one does not overwrite it.
        var generation: UInt64 = 0
        /// The core state to settle the next packet on; nil for an authority that cannot install prepared packets.
        var fork: MingaCoreFork?
        var presentation: PresentationBase
    }

    private let base: Mutex<Base>

    init(fork: MingaCoreFork?, presentation: PresentationBase) {
        base = Mutex(Base(fork: fork, presentation: presentation))
    }

    /// Settles one packet's deliveries on the last prepared state and prepares each applied frame's publication. Returns nil, leaving `deliveries` untouched, when there is no fork to settle on; the dispatcher then settles the packet the ordinary way. Call it on the thread that framed the packet.
    package func prepare(_ deliveries: MingaInboundDeliveries) -> PreparedPacket? {
        let (generation, fork, presentation) = base.withLock { ($0.generation, $0.fork, $0.presentation) }
        guard let fork else { return nil }
        let core = fork.prepare(deliveries)
        var current = presentation
        let publications = core.steps.map { step -> PreparedPublication? in
            guard case .settled(let settlement) = step.step, settlement.status == .applied else { return nil }
            let publication = PreparedPublication.prepare(
                settlement: settlement, editor: step.editor, chrome: step.chrome, conversation: step.conversation, after: current
            )
            current = publication.result
            return publication
        }
        base.withLock { base in
            guard base.generation == generation else { return }
            base.fork = core.resultFork
            base.presentation = current
        }
        return PreparedPacket(core: core, publications: publications)
    }

    /// Replaces the state the next packet is prepared on with what the dispatcher has published.
    func resync(fork: MingaCoreFork?, presentation: PresentationBase) {
        base.withLock { base in
            base.generation &+= 1
            base.fork = fork
            base.presentation = presentation
        }
    }
}
