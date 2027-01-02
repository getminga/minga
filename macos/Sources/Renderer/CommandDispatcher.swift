/// Publishes what the shared Rust core commits onto FrameState and GUIState, triggering rendering.
///
/// Rendering is semantic-first: content flows through gui_window_content (0x80)
/// and the dedicated gui_* opcodes, which the core decodes and commits. Swift
/// never decodes a packet.
///
/// ## Frame transactions (#2747)
///
/// Every BEAM frame is bracketed by `begin_frame` and `commit_frame`. The reader
/// thread frames each packet through the core's framer, and on the main thread
/// the `FrameCommitAuthority` (the shared Rust core, `EditorCoreSession`) settles
/// its deliveries in wire order: it alone decides whether each frame commits,
/// checks its identity, content and resource weight, and answers the BEAM.
/// A frame publishes in one focused GUI publication boundary only when the core
/// applied it, so an invalid frame cannot partially publish. What it publishes is
/// the core's: the committed editor, chrome and conversation, and what the frame
/// changed (`MingaFrameFacts`).
///
/// A rejection from the core publishes nothing and, when the core asks
/// for recovery, raises a subtle resync-pending hint (`GUIState.resyncState`)
/// until a keyframe commits. Shell effects (title, window background,
/// clipboard, fonts and registered fonts, protocol errors, quit responses,
/// desktop notifications, the link cursor, presentation operations, the file
/// dialog, file location actions and drop results) come only from the core's
/// effect queue, drained once after each settlement.
/// Extension runtime messages are effects of the frame that carried them too:
/// each reaches `GUIState.frontendExtensions` once, in wire order, right after
/// the frame publishes.

import MingaProtocol
import MingaRustCore
import MingaUI
import Foundation
import AppKit
import os

private enum FileTreeNavigationCodepoints {
    static let downKey: UInt32 = 106
    static let upKey: UInt32 = 107
    static let downArrow: UInt32 = 57353
    static let upArrow: UInt32 = 57352
}

private enum CompletionNavigationCodepoints {
    static let ctrlN: UInt32 = 110
    static let ctrlP: UInt32 = 112
    static let downArrow: UInt32 = 57353
    static let upArrow: UInt32 = 57352
    static let ctrlModifier: UInt8 = 0x02
}

/// Application-owned work emitted by the dispatcher after state publication.
///
/// The dispatcher preserves these values until the app boundary so adding a case
/// requires one explicit handling decision in `AppDelegate`.
package enum ApplicationCommitEffect: Equatable {
    case fontChanged(family: String, size: UInt16, ligatures: Bool, weight: UInt8)
    case scrollPresentationReset(windowID: UInt16)
    case titleChanged(String)
    case windowBackgroundChanged(red: UInt8, green: UInt8, blue: UInt8)
    /// The active tab's unsaved state changed; the app projects it onto the window's close button.
    case documentEditedChanged(Bool)
    case linkCursorChanged(Bool)
    case lineSpacingChanged(Float)
    /// The committed frame started or stopped drawing gutter margins, which changes the text inset the editor reports.
    case gutterMarginsChanged(Bool)
    case cursorAnimationChanged(Bool)
    case focusOwnerChanged(Wire.FocusOwner)
    case accessibilityModeChanged(String)
    case agentChatVisibilityChanged(Bool)
    case agentDesktopNotification(AgentDesktopNotification)
    case nativeFileLocationAction(NativeFileLocationAction)
    /// The BEAM's answer to a drop: the editor announces it and flashes a refusal it did not foresee.
    case dropResult(DropResult)
    /// Opens (objectID > 0, focused) or dismisses (objectID == 0) an inline object preview popover.
    case inlineObjectPreview(windowID: UInt16, objectID: UInt32)
    /// How many tasks need you changed; the app shows it on the Dock badge while it is in the background.
    case needsYouCountChanged(Int)
}

private enum CommitEffect {
    case application(ApplicationCommitEffect)
    case nativeFocus(Wire.FocusOwner, changed: Bool)
    case warningLog(String)
}

/// Publishes the core's committed frames to FrameState (metadata) and GUIState (chrome).
@MainActor
package final class CommandDispatcher {
    package typealias ApplicationEffectSink = @MainActor (ApplicationCommitEffect) -> Void

    /// Per-frame metadata for the Metal render pass.
    package var frameState: FrameState

    /// Font manager for per-span font family support.
    package var fontManager: FontManager?

    package weak var editorFocusPolicy: EditorFocusPolicy?

    /// Called after publication of a new committed editor snapshot, not a chrome-only frame.
    package var onFrameReady: (() -> Void)?

    /// Called after each `commit_frame` command so recovery logic knows the
    /// BEAM is still responding to input (formerly `onBatchEnd`, renamed for the
    /// frame-transaction model in #2219 child D).
    package var onFramePresented: ((UInt32) -> Void)?

    /// Called when the core rejects a frame for recovery and no keyframe is already awaited. The
    /// parameter is `last_good_frame_seq`, the core's committed frame_seq (0 for none). A test seam:
    /// production recovery is driven by the core's `frame_rejected` status.
    package var onRequestKeyframe: ((UInt32) -> Void)?

    /// Delivers one out-of-band `reset_probe(epoch)` after resetting protocol state so the app sends an epoch-tagged `ready`.
    package var onResetProbe: ((UInt32) -> Void)?

    /// Delivers the BEAM-owned result for one correlated AppKit quit request.
    package var onApplicationQuitResponse: ((ApplicationQuitResponse) -> Void)?

    /// Presents one correlated BEAM-owned native file-dialog request.
    package var onFileDialogRequest: ((NativeFileDialogRequest) -> Void)?

    /// Called once after the first `commit_frame` is received from the BEAM.
    /// Used in bundle mode to flush pending file URLs after the BEAM is ready.
    package var onFirstRender: (() -> Void)?

    /// Tracks the last mode to detect changes.
    private var lastMode: EditorMode = .normal
    private var lastNeedsYouCount = 0

    /// Tracks the last emitted line spacing so the `lineSpacingChanged` effect is
    /// detected against prior committed state. Publication installs the snapshot's
    /// `frameState` (which already carries the staged line spacing) before the
    /// prepared `gui_line_spacing` command replays, so a `frameState`-local delta
    /// check would always miss the change (#2999 AC6 staging).
    private var lastLineSpacing: Float = 1.0

    /// The last emitted `documentEditedChanged` value. Only deduplicates the
    /// effect; the value itself is always derived from committed tab bar state.
    private var lastDocumentEdited = false

    /// All GUI chrome sub-states. Injected at init from AppDelegate.
    /// Non-optional: forgetting to wire this is a compile-time error.
    package let guiState: GUIState
    private let applicationEffectSink: ApplicationEffectSink

    /// Local identity of the BEAM connection whose packets may mutate this dispatcher.
    package private(set) var connectionID: UInt64 = 0

    /// Records input-to-apply and input-to-presentation as separate milestones.
    /// A committed transaction marks apply only; Metal owns submission/completion.
    package let latency = LatencyRecorder()

    /// Correlates exact presentation postconditions without depending on telemetry.
    package let operationReadiness = OperationReadinessTracker()

    /// Input sequence attached to the newest committed editor snapshot awaiting a draw.
    private var pendingPresentationInputSeq: UInt32 = 0
    /// A chrome-only echo may precede an editor commit with the same input. It never owns a Metal draw.
    private var chromeOnlyInputSeq: UInt32 = 0

    /// The newest complete committed editor snapshot available for Metal submission.
    package private(set) var committedEditorSnapshot: CommittedEditorSnapshot?
    /// The presentation the last published frame left: the core chrome, conversation and editor panes it published, its task review document and transcripts. The next frame is prepared after it, on the reader thread or, on the ordinary path, here; a surface is applied when the next chrome holds a command this one does not share, which is when a frame sent it.
    private var published = PresentationBase.initial()
    /// Prepares each packet on the protocol reader thread, after the presentation this dispatcher last published (#5804).
    package let preparer: FramePreparer
    /// Packets prepared on the reader thread that this dispatcher could not install, because the core's state or the published presentation was not the one the packet was prepared on, and settled the ordinary way instead. Zero in normal operation.
    package private(set) var preparedFallbackCount = 0
    /// Packets whose steps were all installed as the reader thread prepared them.
    package private(set) var preparedInstallCount = 0
    /// Packets that reached `dispatch(_:)` unprepared and were prepared here, on the main thread. A recorded replay or a test frames packets without a reader thread, so this counts up there; in the app the reader prepares every packet (`readerPrepares`), so anything here is main-thread work the reader should have done.
    package private(set) var preparedOnMainCount = 0
    /// Whether a protocol reader prepares every packet before it reaches `dispatch(_:)` (`ProtocolReader`'s `prepare` closure, wired by the app). A debug build then stops on a packet that arrives unprepared, so an unwired reader cannot quietly move the preparation back onto the main thread.
    package var readerPrepares = false
    /// Publishes the main transcript of each committed conversation onto the agent chat, building entries only for the messages a frame added.
    package let mainTranscript = CoreTranscriptPublisher(.main)
    /// Publishes the open subagent peek's child transcript onto the peek's chat state.
    package let peekTranscript = CoreTranscriptPublisher(.peek)


    /// Whether the last committed editor draws gutter margins beside every pane's text, an input to the
    /// text inset the frontend reports (ADR-0001, #5436). Like `frameState.lineSpacing`, it survives a BEAM
    /// reconnect, so `ready` reports what an unchanged resize reports. The replacement BEAM's first committed frame replaces it.
    package private(set) var drawsGutterMargins = false

    /// The exact editor presentation associated with the last successful Metal presentation.
    package private(set) var visibleEditorPresentation: VisibleEditorPresentation?
    package let textPresentationLeases = TextPresentationLeases()

    private var scrollEditHistory = MingaScrollEditHistory()

    /// Rebases a tracked scroll line from `fromBufferSequence` to `toBufferSequence` using recorded
    /// contiguous `0xA2` splice shifts. If history is incomplete or a non-splice snapshot occurred,
    /// clamps cleanly without synthesizing movement from committed anchor deltas (`NoDoubleCount`).
    package func rebaseScrollLine(
        _ line: UInt32,
        windowId: UInt16,
        fromBufferSequence: UInt64,
        toBufferSequence: UInt64,
        maxTextLine: UInt32
    ) -> UInt32 {
        guard fromBufferSequence != toBufferSequence else { return line }
        return scrollEditHistory.rebase(
            line, windowID: windowId, fromBufferSequence: fromBufferSequence,
            toBufferSequence: toBufferSequence, maxFallbackLine: maxTextLine
        )
    }

    /// Backward-compatible view of the visible semantic snapshot.
    package var visibleEditorSnapshot: CommittedEditorSnapshot? { visibleEditorPresentation?.snapshot }

    /// The committed editor frame identity awaiting Metal presentation, owned by the editor lifecycle rather than telemetry.
    private var pendingEditorPresentationFrame: GUICommittedFrame?

    package var onOperationNativeResult: ((NativeOperationResult) -> Void)? {
        get { operationReadiness.onResult }
        set { operationReadiness.onResult = newValue }
    }
    package var onNativePresentationObservation: ((NativePresentationEvidence) -> Void)?
    package var requestPresentationFocus: (() -> Bool)?

    /// Captures the newest applied input sequence without consuming it.
    package func capturePresentationInputSeq() -> UInt32 { pendingPresentationInputSeq }

    /// Consumes only the correlation captured by an actual Metal submission.
    /// A newer committed input sequence remains pending for its own submission.
    package func acknowledgePresentationSubmission(inputSeq: UInt32) {
        guard inputSeq != 0, pendingPresentationInputSeq == inputSeq else { return }
        pendingPresentationInputSeq = 0
    }

    /// Returns the committed editor frame waiting for native Metal presentation.
    package func pendingPresentationFrame() -> GUICommittedFrame? {
        pendingEditorPresentationFrame
    }

    /// Promotes the exact captured presentation after its drawable presents successfully.
    package func promoteVisibleEditorPresentation(snapshot: CommittedEditorSnapshot, localTransform: EditorLocalPresentationTransform?) {
        promoteVisibleEditorPresentation(
            snapshot: snapshot,
            localTransform: localTransform,
            connectionID: connectionID
        )
    }

    /// Promotes a presentation only when its asynchronous submission belongs to the live connection.
    package func promoteVisibleEditorPresentation(
        snapshot: CommittedEditorSnapshot,
        localTransform: EditorLocalPresentationTransform?,
        geometry: PresentedEditorGeometry? = nil,
        textLayout: PresentedTextLayout? = nil,
        connectionID: UInt64
    ) {
        guard self.connectionID == connectionID else { return }
        let presentedFrame = editorFrame(for: snapshot, connectionID: connectionID)
        if let visibleFrame = visibleEditorSnapshot.map(editorFrame(for:)),
           Self.isPresentedFrame(presentedFrame, olderThan: visibleFrame) {
            return
        }

        visibleEditorPresentation = VisibleEditorPresentation(snapshot: snapshot, localTransform: localTransform, textLayout: textLayout, geometry: geometry)
        guiState.actMenuState.updatePresentedCaret(geometry?.caret)
        textPresentationLeases.present(snapshot)
        if pendingEditorPresentationFrame == presentedFrame {
            pendingEditorPresentationFrame = nil
        }
    }

    /// Test and compatibility seam for callers that have no frontend-local transform.
    package func promoteVisibleEditorSnapshot(_ snapshot: CommittedEditorSnapshot) {
        promoteVisibleEditorPresentation(snapshot: snapshot, localTransform: nil)
    }

    private func editorFrame(for snapshot: CommittedEditorSnapshot) -> GUICommittedFrame {
        editorFrame(for: snapshot, connectionID: connectionID)
    }

    private func editorFrame(for snapshot: CommittedEditorSnapshot, connectionID: UInt64) -> GUICommittedFrame {
        GUICommittedFrame(connectionID: connectionID, generation: snapshot.generation, frameSeq: snapshot.frameSeq)
    }

    private static func isPresentedFrame(_ lhs: GUICommittedFrame, olderThan rhs: GUICommittedFrame) -> Bool {
        if lhs.generation != rhs.generation { return lhs.generation < rhs.generation }
        return lhs.frameSeq < rhs.frameSeq
    }

    /// Discards an applied frame that cannot acquire a drawable/presentation path.
    package func discardPendingPresentation(reason: LatencyRecorder.DiscardReason) {
        discardPendingPresentationSample(reason: reason)
        let outcome: GUIFramePresentationMetrics.Outcome = reason == .hidden ? .hidden : .unavailable
        guiState.presentationMetrics.discard(domain: .editor, outcome: outcome, frame: pendingEditorPresentationFrame)
        operationReadiness.discard(
            frame: pendingEditorPresentationFrame,
            outcome: reason == .hidden ? .hidden : .unavailable
        )
        pendingEditorPresentationFrame = nil
    }

    /// Drops latency telemetry while retaining the exact committed frame for an event-driven occlusion retry.
    package func deferOccludedPresentation() {
        discardPendingPresentationSample(reason: .occluded)
    }

    private func discardPendingPresentationSample(reason: LatencyRecorder.DiscardReason) {
        if pendingPresentationInputSeq != 0 {
            latency.discard(seq: pendingPresentationInputSeq, reason: reason)
            pendingPresentationInputSeq = 0
        }
    }

    /// Resolves readiness only after the exact committed snapshot reaches the Metal completion boundary.
    func resolvePresentedOperation(
        snapshot: CommittedEditorSnapshot,
        focusReady: Bool,
        connectionID: UInt64
    ) {
        guard self.connectionID == connectionID,
              visibleEditorSnapshot?.generation == snapshot.generation,
              visibleEditorSnapshot?.frameSeq == snapshot.frameSeq
        else { return }
        if let target = snapshot.metadata.presentationTarget {
            onNativePresentationObservation?(NativePresentationEvidence(
                targetToken: target.token,
                applicationRevision: target.applicationRevision,
                generation: snapshot.generation,
                frameSeq: snapshot.frameSeq,
                windowID: target.windowID,
                focusReady: focusReady,
                boundary: .metalDrawableCompleted
            ))
        }
        operationReadiness.observePresented(snapshot, focusReady: focusReady)
    }

    func nativePresentationFailed(frame: GUICommittedFrame, outcome: NativeOperationResult.Outcome) {
        operationReadiness.discard(frame: frame, outcome: outcome)
    }

    // MARK: - Frame settlement (#2219 child D)

    /// Reports how the core settled each frame, after Swift published or rejected it. The core has already queued the status; this only observes it.
    package var onTransactionResult: ((FrameTransactionResult) -> Void)?

    /// Decides every frame's commit and status: the shared Rust core (`EditorCoreSession`), or in previews and tests a harness that passes every call to a core of its own. The initializer has no default, so a call site cannot bypass the core by forgetting to choose.
    package let frameAuthority: FrameCommitAuthority

    /// Changes whenever the connection is retired or replaced, so a delivery in progress can tell that what is left of it belongs to a connection that is gone.
    private var deliveryEpoch: UInt64 = 0
    private var connectionRetired = false

    /// Number of focused publication-boundary entries, exposed for instrumentation.
    package private(set) var publicationCount = 0

    /// Cost of the most recently published frame in changed-domain operations.
    package private(set) var lastPublicationOperationCounts: PreparedFrameOperationCounts?

    /// The frame_seq the core last committed (0 for none), read from the core, never tracked here.
    package var lastCommittedFrameSeq: UInt32 { frameAuthority.committedFrame?.frameSeq ?? 0 }
    /// The generation the core last committed (0 for none).
    package var lastCommittedGeneration: UInt32 { frameAuthority.committedFrame?.generation ?? 0 }
    /// The input correlation sequence the last published frame echoed (0 for none). A frame that echoes an `input_barrier` sequence reflects every event sent before that barrier.
    private(set) var lastCommittedInputSeq: UInt32 = 0

    /// Resync is complete only when a keyframe commits after a recovery rejection.
    /// A keyframe the core rejects triggers one fresh request, while delta frames
    /// rejected before that keyframe stay debounced.
    private enum ResyncRecoveryState: Equatable {
        case clean
        case awaitingKeyframe
    }
    private var resyncRecoveryState: ResyncRecoveryState = .clean

    /// The slot set a gui_theme must carry. The shared Rust core refuses a frame whose theme lacks one (`REQUIRED_THEME_SLOTS` in minga-model holds the same list); missing slots are a protocol bug, not a theme fallback case. Tests and previews build complete themes from it.
    package static let requiredThemeSlots: [UInt8] = [
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A,
        0x0B, 0x0C, 0x0D, 0x0E, 0x0F,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, GUI_COLOR_SURFACE_ALT, 0x2A,
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A,
        0x40,
        0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x5B,
        0x5C, 0x5D, 0x5E, 0x5F, 0x60, 0x61,
        0x62,
        0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE,
    ]

    package init(
        cols: UInt16, rows: UInt16, guiState: GUIState,
        frameAuthority: FrameCommitAuthority,
        applicationEffectSink: @escaping ApplicationEffectSink
    ) {
        self.frameAuthority = frameAuthority
        self.frameState = FrameState(cols: cols, rows: rows)
        self.guiState = guiState
        self.applicationEffectSink = applicationEffectSink
        preparer = FramePreparer(fork: frameAuthority.fork(), presentation: published)
    }

    /// Installs a replacement BEAM connection and clears every identity-bound protocol authority.
    package func replaceConnection(with connectionID: UInt64) {
        guard self.connectionID != connectionID else { return }
        deliveryEpoch &+= 1
        connectionRetired = false

        latency.replaceConnection()
        guiState.presentationMetrics.replaceConnection()
        self.connectionID = connectionID

        // The grid and its configured line spacing are presentation inputs to the row
        // fit, not connection authority. Keeping them makes reconnect report the rows a
        // normal resize reports; a replacement BEAM that sends another spacing still
        // emits `lineSpacingChanged` and an ordinary resize (#2816).
        var replacementFrameState = FrameState(cols: frameState.cols, rows: frameState.rows)
        replacementFrameState.lineSpacing = frameState.lineSpacing
        frameState = replacementFrameState
        lastMode = .normal
        if lastNeedsYouCount != 0 {
            lastNeedsYouCount = 0
            applicationEffectSink(.needsYouCountChanged(0))
        }
        lastDocumentEdited = false
        pendingPresentationInputSeq = 0
        chromeOnlyInputSeq = 0
        textPresentationLeases.replaceConnection()
        committedEditorSnapshot = nil
        published = .initial()
        mainTranscript.replaceConnection()
        peekTranscript.replaceConnection()
        visibleEditorPresentation = nil
        guiState.actMenuState.updatePresentedCaret(nil)
        guiState.actMenuState.keyboardPresentation.reset()
        guiState.actMenuState.requestPresentation.reset()
        pendingEditorPresentationFrame = nil
        operationReadiness.replaceConnection()

        lastPublicationOperationCounts = nil
        lastCommittedInputSeq = 0
        frameAuthority.replaceConnection()
        preparer.resync(fork: frameAuthority.fork(), presentation: published)
        resyncRecoveryState = .clean

        fontManager?.resetProtocolRegistrations()
        guiState.resetProtocolConnection()
        applicationEffectSink(.linkCursorChanged(false))
        applicationEffectSink(.agentChatVisibilityChanged(false))
        applicationEffectSink(.documentEditedChanged(false))
    }

    /// The transport was retired with no replacement yet: the packet being dispatched, and any still queued, belong to a connection that is gone. Its rest must not run, and nothing it settles may be written.
    package func retireConnection() {
        deliveryEpoch &+= 1
        connectionRetired = true
    }

    /// Returns true when a queued delivery or asynchronous callback belongs to the live connection.
    func isCurrentConnection(_ connectionID: UInt64) -> Bool {
        self.connectionID == connectionID
    }

    /// Entry point from the protocol reader: one packet, as the core's deliveries, which the reader thread settled ahead of time and prepared (`InboundPacket.prepared`). This installs each frame and publishes it, writes the core's status and runs the effects the core queued, in wire order, all in this one call, before the reader may read the next packet. A packet framed without a reader thread (a recorded replay, a test) is prepared here the same way, and a packet with nothing to prepare on is settled the ordinary way.
    package func dispatch(_ packet: InboundPacket) {
        if let prepared = packet.prepared {
            install(prepared)
        } else if let prepared = preparer.prepare(packet.deliveries) {
            preparedOnMainCount += 1
            assert(!readerPrepares, "a packet reached the main thread unprepared while the protocol reader prepares packets")
            install(prepared)
        } else {
            frameAuthority.receive(packet.deliveries)
            settleDeliveries()
        }
    }

    /// Dispatches one queued packet only when its handoff belongs to the live connection.
    package func dispatch(_ packet: InboundPacket, connectionID: UInt64) {
        guard isCurrentConnection(connectionID), !connectionRetired else { return }
        dispatch(packet)
    }

    /// Installs a packet the reader thread prepared, one step at a time in wire order: the core takes the state the step left, then Swift publishes or rejects the frame, its effects run and its status is written, as `settleDeliveries` does for a step the core settles here. A step is installed only when the core's state is the one the reader settled it on and the published presentation is the one the reader prepared it after; from the first step that is not, the rest of the packet is settled the ordinary way and counted in `preparedFallbackCount`.
    ///
    /// This is the main thread's whole turn for a prepared packet: it checks, installs and assigns, and reads nothing from the core's snapshots.
    private func install(_ packet: PreparedPacket) {
        // An effect or callback can run a nested run loop (a modal alert) that retires or replaces the connection. Everything after that belongs to the old connection and must not run or be answered.
        let connection = deliveryEpoch
        for (index, step) in packet.core.steps.enumerated() {
#if MINGA_VISIBLE_RESPONSE
            let settleStarted = CACurrentMediaTime()
#endif
            let publication = packet.publications[index]
            guard publication.map({ $0.baseID == published.id }) ?? true, frameAuthority.install(packet.core, step: index) else {
                fallBack(packet, from: index)
                return
            }
            switch step.step {
            case .exhausted:
                continue
            case .outOfBand:
                for effect in step.effects {
                    apply(effect)
                    guard deliveryEpoch == connection else { return }
                }
            case .settled(let settlement):
#if MINGA_VISIBLE_RESPONSE
                VisibleTrace.record(.begin(generation: settlement.generation, frame: settlement.frameSeq), at: settleStarted)
#endif
                guard settle(settlement, publication: publication, effects: step.effects, connection: connection, acknowledge: {
                    frameAuthority.write(step.statuses)
                }) else { return }
            }
        }
        preparedInstallCount += 1
    }

    /// Settles the rest of a prepared packet the ordinary way, from the first step that could not be installed, and has the next packet prepared on what that published.
    private func fallBack(_ packet: PreparedPacket, from index: Int) {
        preparedFallbackCount += 1
        PortLogger.warn("A packet prepared on the reader thread did not match the published frame at step \(index); settling it on the main thread")
        frameAuthority.receive(packet.core, from: index)
        settleDeliveries()
        preparer.resync(fork: frameAuthority.fork(), presentation: published)
    }

    /// Settles every delivery the core holds, in wire order, on the main thread: the ordinary path, for a packet nothing could be prepared for and for the rest of a prepared packet that could not be installed.
    private func settleDeliveries() {
        // An effect or callback can run a nested run loop (a modal alert) that retires or replaces the connection. Everything after that belongs to the old connection and must not run or be answered.
        let connection = deliveryEpoch
        while true {
#if MINGA_VISIBLE_RESPONSE
            // A frame's trace begins where the main thread starts settling it, as it began at its begin_frame when Swift staged frames.
            let settleStarted = CACurrentMediaTime()
#endif
            switch frameAuthority.step() {
            case .exhausted:
                return
            case .outOfBand:
                // A background set before the frame in wire order sets `frameState.defaultBg`, which the frame's editor snapshot draws on when the core applies it.
                for effect in frameAuthority.takeEffects() {
                    apply(effect)
                    guard deliveryEpoch == connection else { return }
                }
            case .settled(let settlement):
#if MINGA_VISIBLE_RESPONSE
                VisibleTrace.record(.begin(generation: settlement.generation, frame: settlement.frameSeq), at: settleStarted)
#endif
                // The frame's own effects, queued as the core committed it.
                let effects = frameAuthority.takeEffects()
                // The editor, chrome and conversation the core committed with the frame, read at the same settlement so they come from one frame.
                let publication = settlement.status == .applied
                    ? PreparedPublication.prepare(
                        settlement: settlement, editor: frameAuthority.editorSnapshot(), chrome: frameAuthority.chromeSnapshot(),
                        conversation: frameAuthority.conversationSnapshot(), after: published
                    )
                    : nil
                guard settle(settlement, publication: publication, effects: effects, connection: connection, acknowledge: {
                    frameAuthority.acknowledge()
                }) else { return }
            }
        }
    }

    /// Publishes the frame the core applied (`publication`), or carries out a settlement that published nothing, then runs the frame's effects. Returns false when an effect retired or replaced the connection, so nothing after it may run.
    private func settle(
        _ settlement: MingaFrameSettlement, publication: PreparedPublication?, effects: [MingaCoreEffect],
        connection: UInt64, acknowledge: () -> Void
    ) -> Bool {
        let published = settlement.status == .applied && publication != nil
        if let publication, published {
            publishApplied(publication, effects: effects, connection: connection, acknowledge: acknowledge)
        } else {
            settled(settlement)
            if deliveryEpoch == connection { acknowledge() }
        }
        guard deliveryEpoch == connection else { return false }
        for effect in effects where !(published && effect.isRegisteredFont) {
            apply(effect)
            guard deliveryEpoch == connection else { return false }
        }
        return true
    }

    /// Publishes the frame the core applied, as prepared from what the core committed with it.
    private func publishApplied(
        _ publication: PreparedPublication, effects: [MingaCoreEffect], connection: UInt64,
        acknowledge: () -> Void
    ) {
        // A background committed with the frame is part of what the frame draws.
        if let rgb = effects.lastWindowBackground {
            frameState.defaultBg = rgb
        }
        // So are the fonts it registered, which its rows' spans name: they are registered before the frame publishes, and not again with its other effects.
        for effect in effects where effect.isRegisteredFont {
            apply(effect)
            guard deliveryEpoch == connection else { return }
        }
        let settlement = publication.settlement
        let frameSeq = settlement.frameSeq
        let inputSeq = settlement.inputSeq
        let clearsResync = settlement.baseFrameSeq == 0 && resyncRecoveryState == .awaitingKeyframe
        if clearsResync { resyncRecoveryState = .clean }
        lastCommittedInputSeq = inputSeq
        let publishInterval = frameTransactionSignposter.beginInterval("FramePublish", id: .exclusive, "frame=\(frameSeq, privacy: .public)")
        let applicationEffects = publish(
            publication, clearsResync: clearsResync, deliversExtensionRuntime: effects.contains(where: \.isExtensionRuntime)
        )
        guiState.pickerState.acknowledgeNavigation(inputSequence: inputSeq)
        frameTransactionSignposter.endInterval("FramePublish", publishInterval)

        // The drawer and decoded owner are now installed. A nested AppKit loop
        // in a responder effect or callback must enqueue raw keys after this ACK.
        guard deliveryEpoch == connection else { return }
        acknowledge()
        for effect in applicationEffects {
            replay(effect)
            guard deliveryEpoch == connection else { return }
        }
        refreshConversationPaneGeometry()

        os_signpost(.event, log: renderLog, name: "SemanticApply", "frame=%{public}u input=%{public}u", frameSeq, inputSeq)
#if MINGA_VISIBLE_RESPONSE
        VisibleTrace.record(.apply(generation: settlement.generation, frame: frameSeq, input: inputSeq,
                                   mode: guiState.statusBarState.modeName, drawer: guiState.whichKeyState.visible))
#endif
        let publishesEditor = publication.panes != nil
        trackPresentationInput(inputSeq, publishesEditor: publishesEditor)
        onTransactionResult?(.applied(generation: settlement.generation, frameSeq: frameSeq))
        guard deliveryEpoch == connection else { return }
        if let firstRender = onFirstRender {
            onFirstRender = nil
            firstRender()
            guard deliveryEpoch == connection else { return }
        }
        onFramePresented?(inputSeq)
        guard deliveryEpoch == connection else { return }
        if publishesEditor { onFrameReady?() }
    }

    private func trackPresentationInput(_ inputSeq: UInt32, publishesEditor: Bool) {
        latency.markApplied(seq: inputSeq)
        // The core echoes the latest processed input. A different nonzero echo closes the previous
        // chrome-only candidate; zero merely means this commit carries no correlation.
        if chromeOnlyInputSeq != 0, inputSeq != 0, inputSeq != chromeOnlyInputSeq {
            latency.finishWithoutEditorPresentation(seq: chromeOnlyInputSeq)
            chromeOnlyInputSeq = 0
        }
        if publishesEditor {
            if pendingPresentationInputSeq != 0, pendingPresentationInputSeq != inputSeq {
                latency.discard(seq: pendingPresentationInputSeq, reason: .superseded)
            }
            pendingPresentationInputSeq = inputSeq
            if chromeOnlyInputSeq == inputSeq { chromeOnlyInputSeq = 0 }
        } else if inputSeq != pendingPresentationInputSeq, inputSeq != 0 {
            chromeOnlyInputSeq = inputSeq
        }
    }

    /// The sole committed-GUI publication boundary: assigns what `publication` prepared. `deliversExtensionRuntime` says the frame's effects, which run right after it, hand messages to extension runtimes; the window overlay those runtimes draw in counts as changed by the frame.
    private func publish(
        _ publication: PreparedPublication, clearsResync: Bool, deliversExtensionRuntime: Bool = false
    ) -> [CommitEffect] {
        let transaction = publication.transaction
        var finalImpact = transaction.impact
        if clearsResync || deliversExtensionRuntime { finalImpact.formUnion(.windowOverlay) }
        let committed = GUICommittedFrame(
            connectionID: connectionID,
            generation: transaction.generation,
            frameSeq: transaction.frameSeq
        )
        let priorSnapshot = committedEditorSnapshot
        var effects: [CommitEffect] = []
        if let theme = transaction.theme {
            guiState.replaceTheme(slots: theme.slots)
            frameState.gutterColors = GutterThemeColors(theme: guiState.themeColors)
        }
        if let unshown = publication.taskReviewWarning { PortLogger.warn(unshown) }
        // Install the committed editor snapshot, the sole editor authority, before any derived projection: the panes the frame changed, joined to the frame state and theme. Editor window content, gutter, geometry, cursor, split and active-window state is never mirrored back into FrameState; the snapshot's own frameState carries only chrome and theme render metadata.
        if let panes = publication.panes {
            var state = frameState
            if !publication.republished, let lineSpacing = transaction.facts?.lineSpacing { state.lineSpacing = lineSpacing }
            // A frame that changed none of the panes but a core-owned surface drawn in the editor publishes the committed panes again with the current grid, so the task review's nodes appear with their window's content in this frame and a placement fits the grid it was sent for.
            if publication.republished { finalImpact.formUnion(.editor) }
            let snapshot = CommittedEditorSnapshot(panes: panes, frameState: state, themeColors: guiState.themeColors)
            frameState = snapshot.frameState
            committedEditorSnapshot = snapshot
            guiState.taskReviewPaneState.publish(snapshot.surfaces.compactMap { surface in
                surface.review.map { TaskReviewPane(document: $0, content: surface.content,
                                                    residentCursor: surface.residentSemantics?.cursor) }
            })
            guiState.splitPaneHeaderState.publish(snapshot.surfaces.compactMap { surface in
                guard let identity = surface.content.fileIdentity, identity.showsLabel else { return nil }
                return SplitPaneHeaderEntry(
                    id: surface.windowId,
                    generation: surface.content.accessibilityGeneration,
                    totalRect: surface.paneGeometry.totalRect,
                    fileIdentity: identity,
                    fileIcon: surface.content.fileIcon,
                    reviewSource: surface.content.reviewSource
                )
            })
            if guiState.presentFocusedFile(snapshot.focusedFileIdentity) {
                finalImpact.formUnion(.shell)
            }
            if drawsGutterMargins != snapshot.drawsGutterMargins {
                drawsGutterMargins = snapshot.drawsGutterMargins
                effects.append(.application(.gutterMarginsChanged(drawsGutterMargins)))
            }
            textPresentationLeases.commit(snapshot)
            operationReadiness.observeCommitted(snapshot)
            if finalImpact.contains(.editor) {
                pendingEditorPresentationFrame = committed
            }
            // The resident-window backing is a read-only projection of the snapshot consumed by extension overlays (chrome-only GUI state); it is never the seed for the next transaction. Metadata-only snapshots do not rewrite an identical observable projection.
            if let facts = transaction.facts, transaction.editorSnapshot != nil, facts.windowsChanged {
                projectResidentWindows(
                    from: snapshot,
                    priorSnapshot: priorSnapshot,
                    stateChangedWindowIds: facts.keyframe ? snapshot.windowIds : facts.stateChanged,
                    effects: &effects
                )
            }
        }
        if let facts = transaction.facts {
            applyEditorSettings(facts, effects: &effects)
        }
        let chrome = publication.chrome
        if let update = chrome?.statusBar {
            apply(update, effects: &effects)
            finalImpact.formUnion(.shell)
        }
        if let transcript = publication.mainTranscript {
            mainTranscript.publish(transcript, to: guiState.agentChatState)
            finalImpact.formUnion([.shell, .editor])
        }
        if let transcript = publication.peekTranscript {
            peekTranscript.publish(transcript, to: guiState.subagentPeekState.transcript)
            finalImpact.formUnion(.shell)
        }
        if let peek = chrome?.subagentPeek {
            guiState.subagentPeekState.publish(metadata: peek)
            finalImpact.formUnion(.shell)
        }
        if let details = chrome?.subagentPeekDetails {
            guiState.subagentPeekState.publish(details: details)
            finalImpact.formUnion(.shell)
        }
        // The chat applies after the transcript it may hide, as the staged chat command did.
        if let chat = publication.agentChat { applyAgentChat(chat, impact: &finalImpact, effects: &effects) }
        if let chrome {
            applyKeyboardOverlays(chrome, impact: &finalImpact)
            applyAgentSurfaces(chrome, impact: &finalImpact)
            applyEditorPopups(chrome, impact: &finalImpact)
            applySidebarSurfaces(chrome, impact: &finalImpact, effects: &effects)
            applyListDrawers(chrome, impact: &finalImpact)
            applyShellChrome(chrome, impact: &finalImpact)
            applyExtensionChrome(chrome, impact: &finalImpact)
            if let search = chrome.searchState {
                guiState.searchState.update(
                    active: search.active, matchCount: search.matchCount, currentIndex: search.currentIndex,
                    flags: search.flags, query: search.queryText, sessionID: search.sessionID,
                    acknowledgedEditSeq: search.acknowledgedEditSeq, status: search.status
                )
                finalImpact.formUnion(.shell)
            }
            if let owner = chrome.focusOwner {
                if let policy = editorFocusPolicy {
                    let changed = policy.publishFocusOwner(owner)
                    effects.append(.nativeFocus(owner, changed: changed))
                } else {
                    effects.append(.application(.focusOwnerChanged(owner)))
                }
            }
        }
        published = publication.result
        if clearsResync { guiState.resyncState.clear() }
        appendDocumentEditedEffect(effects: &effects)
        guiState.presentationMetrics.beginCommitted(frame: committed, impact: finalImpact)
        publicationCount += 1
        lastPublicationOperationCounts = transaction.operationCounts
        return effects
    }

    /// Applies the line spacing and cursor animation the frame sent, as the core reports them: line spacing goes into the frame state and announces itself only when it changed, and cursor animation announces each value the frame sent.
    private func applyEditorSettings(_ facts: MingaFrameFacts, effects: inout [CommitEffect]) {
        if let spacing = facts.lineSpacing {
            frameState.lineSpacing = spacing
            if lastLineSpacing != spacing {
                lastLineSpacing = spacing
                effects.append(.application(.lineSpacingChanged(spacing)))
            }
        }
        if let enabled = facts.cursorAnimationEnabled {
            effects.append(.application(.cursorAnimationChanged(enabled)))
        }
    }

    /// Project the accepted pane layout using the current native font metrics.
    /// Commits call this after effects, and the native font/scale owner calls
    /// it after metric changes even if the fitted grid did not change.
    func refreshConversationPaneGeometry() {
        guard let snapshot = committedEditorSnapshot, let fontManager else { return }
        guiState.agentChatState.publishConversationPaneGeometry(.init(
            cellWidth: fontManager.cellWidth,
            rowPitch: CGFloat(fontManager.cellHeight) * CGFloat(snapshot.frameState.lineSpacing),
            columns: snapshot.frameState.cols,
            rows: snapshot.frameState.rows,
            verticalSeparators: snapshot.metadata.verticalSeparators,
            horizontalSeparators: snapshot.metadata.horizontalSeparators
        ))
    }

    /// Emits the window's unsaved indicator once every command in the
    /// publication has been installed, so a frame emits at most one settled value.
    /// The status bar describes the focused window's buffer, so its dirty flag is
    /// the window's unsaved state; a conversation is never "unsaved".
    private func appendDocumentEditedEffect(effects: inout [CommitEffect]) {
        let status = guiState.statusBarState
        let edited = status.isDirty && !status.isAgentWindow
        guard edited != lastDocumentEdited else { return }
        lastDocumentEdited = edited
        effects.append(.application(.documentEditedChanged(edited)))
    }

    /// Projects the committed snapshot's window content into the resident-window
    /// backing so extension overlays (chrome-only GUI state) observe it. This is
    /// a one-way projection from the authority; the next transaction seeds from
    /// the snapshot, never from this backing (#2999 AC6). Stale windows absent
    /// from the snapshot are pruned, preserving keyframe prune behavior. A
    /// changed pane can retain its scroll presentation; only a replacement or
    /// removal by the core can reset local scroll or advance its edit history.
    private func projectResidentWindows(
        from snapshot: CommittedEditorSnapshot,
        priorSnapshot: CommittedEditorSnapshot?,
        stateChangedWindowIds: Set<UInt16>,
        effects: inout [CommitEffect]
    ) {
        for surface in snapshot.surfaces where stateChangedWindowIds.contains(surface.windowId) {
            let previous = priorSnapshot?.content(for: surface.windowId)
            let next = surface.content
            guard previous?.projection.window.scrollPresentationRevision != next.projection.window.scrollPresentationRevision
            else { continue }

            if shouldResetScrollPresentation(previous: previous, next: next) {
                scrollEditHistory.reset(windowID: surface.windowId)
                effects.append(.application(.scrollPresentationReset(windowID: surface.windowId)))
            } else if let fromSeq = previous?.scrollPresentation?.bufferSequence,
                      let toSeq = next.scrollPresentation?.bufferSequence, fromSeq != toSeq {
                scrollEditHistory.record(
                    snapshot: next.projection.snapshot, windowID: surface.windowId, fromBufferSequence: fromSeq
                )
            }
        }
        let contents = snapshot.windowContents
        if let priorSnapshot {
            for surface in priorSnapshot.surfaces where contents[surface.windowId] == nil {
                scrollEditHistory.reset(windowID: surface.windowId)
                if surface.content.scrollPresentation?.canPanHorizontally == true {
                    effects.append(.application(.scrollPresentationReset(windowID: surface.windowId)))
                }
            }
        }
        guiState.windowContents = contents
    }

    /// Carries out a settlement that published nothing: a rejection, a reference miss, or a frame the core dropped. The last-good publication stays; the core has already queued the status.
    private func settled(_ settlement: MingaFrameSettlement) {
        // An operation waiting on the presentation target of a frame that will not publish fails at once.
        operationReadiness.reject(target: settlement.presentationTarget.map {
            PresentationTarget(token: $0.token, windowID: $0.windowID, applicationRevision: $0.revision, focusRequired: $0.focusRequired)
        })
        let lastGood = settlement.lastAppliedFrameSeq
        switch settlement.status {
        case .applied:
            // `settleDeliveries` publishes every applied frame.
            break
        case .dropped:
            break
        case .windowRefMiss(let windowID):
            // A reference miss has a targeted BEAM recovery path: keep unrelated surfaces live and do not enter global resync.
            PortLogger.warn("Frame \(settlement.frameSeq) missed window \(windowID); awaiting targeted replacement")
            onTransactionResult?(.windowRefMiss(
                generation: settlement.generation, frameSeq: settlement.frameSeq,
                lastAppliedFrameSeq: lastGood, windowId: windowID
            ))
        case .rejected(let reason, let disposition):
            let description = GeneratedProtocol.FrameRejectionReason(rawValue: reason).map { "\($0)" }
                ?? "reason \(reason)"
            let result = FrameTransactionResult.rejected(
                generation: settlement.generation, frameSeq: settlement.frameSeq,
                lastAppliedFrameSeq: lastGood, reason: reason, disposition: disposition
            )
            if result.isTerminalRejection {
                resyncRecoveryState = .clean
                if guiState.resyncState.pending {
                    guiState.resyncState.clear()
                }
                PortLogger.error("Frame \(settlement.frameSeq) terminally rejected (\(description)); preserving last-good frame \(lastGood)")
            } else {
                let shouldRequestKeyframe = resyncRecoveryState != .awaitingKeyframe || settlement.baseFrameSeq == 0
                resyncRecoveryState = .awaitingKeyframe
                PortLogger.warn("Frame \(settlement.frameSeq) rejected (\(description)); awaiting BEAM recovery from \(lastGood)")
                guiState.resyncState.markPending(
                    lastGoodFrameSeq: lastGood,
                    generation: settlement.generation,
                    rejection: description
                )
                if shouldRequestKeyframe {
                    onRequestKeyframe?(lastGood)
                }
            }
            onTransactionResult?(result)
        }
    }

    private func apply(_ effect: MingaCoreEffect) {
        switch effect {
        case .title(let title):
            applicationEffectSink(.titleChanged(title))
        case .windowBackground(let rgb):
            frameState.defaultBg = rgb
            let (r, g, b) = (UInt8(truncatingIfNeeded: rgb >> 16), UInt8(truncatingIfNeeded: rgb >> 8), UInt8(truncatingIfNeeded: rgb))
            applicationEffectSink(.windowBackgroundChanged(red: r, green: g, blue: b))
            PortLogger.debug("Window bg received: r=\(r) g=\(g) b=\(b)")
        case .clipboard(let target, let text):
            handleClipboardWrite(target: target, text: text)
        case .font(let family, let size, let weight, let ligatures):
            applicationEffectSink(.fontChanged(family: family, size: size, ligatures: ligatures, weight: weight))
        case .fontFallback(let families):
            fontManager?.setFallbackFonts(families)
        case .protocolError(let message):
            // The BEAM rejected this frontend's handshake protocol_version, so ready will never be reached.
            guiState.protocolErrorState.present(message: message)
            PortLogger.error("Protocol error from BEAM: \(message)")
        case .quitResponse(let requestID, let outcome, let dirtyCount, let bufferName, let detail):
            guard let outcome = ApplicationQuitResponse.Outcome(rawValue: outcome) else { return }
            onApplicationQuitResponse?(ApplicationQuitResponse(
                requestID: requestID, outcome: outcome, dirtyCount: dirtyCount,
                bufferName: bufferName, detail: detail
            ))
        case .agentDesktopNotification(let kind, let identity):
            guard identity.count == 16 else { return }
            let id = identity.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            switch kind {
            case 1: applicationEffectSink(.agentDesktopNotification(.needsYou(id)))
            case 2: applicationEffectSink(.agentDesktopNotification(.withdrawn(id)))
            default: break // Terminal-only delivery, never a native notification.
            }
        case .shutdown:
            // renderer_shutdown restores a terminal; a native window has nothing to restore.
            PortLogger.debug("renderer_shutdown received")
        case .extensionRuntime(let extensionID, let channel, let payload):
            guiState.frontendExtensions.dispatch(FrontendExtensionRuntimeMessage(extensionID: extensionID, channel: channel, payload: payload))
        case .needsYouCount:
            // The Dock badge follows the status bar's needs-you section (0x14) as `publish` applies it from the chrome snapshot, which is what the modeline's needs-you segment counts; the core's count also falls back to that segment when the section is absent.
            break
        case .resetProbe(let epoch):
            resyncRecoveryState = .clean
            if guiState.resyncState.pending {
                guiState.resyncState.clear()
            }
            onResetProbe?(epoch)
        case .linkCursor(let active):
            applicationEffectSink(.linkCursorChanged(active))
        case .registerFont(let id, let family):
            fontManager?.registerFont(id: id, name: family)
        case .presentationOperation(let operationID, let targetToken, let windowID, let applicationRevision, _):
            // The one postcondition the protocol has, which the core's decoder holds every operation to, is a visible, focused editor.
            let operation = PresentationOperation(
                operationID: operationID, targetToken: targetToken, windowID: windowID,
                applicationRevision: applicationRevision, focusRequired: true
            )
            operationReadiness.register(operation, currentFocusReady: requestPresentationFocus?() ?? false)
        case .fileDialog(let requestID, let kind, let suggestedPath, _):
            // A suggestion that is not exactly the BEAM's path only prefills the dialog; the user chooses the path it returns.
            guard let kind = NativeFileDialogRequest.Kind(rawValue: kind) else { return }
            onFileDialogRequest?(NativeFileDialogRequest(requestID: requestID, kind: kind, suggestedPath: suggestedPath))
        case .fileLocation(let kind, let path, let openable):
            guard openable, let kind = NativeFileLocationAction.Kind(rawValue: kind) else {
                PortLogger.warn("A file location action for a path the frontend cannot open exactly was ignored: \(path)")
                return
            }
            applicationEffectSink(.nativeFileLocationAction(NativeFileLocationAction(kind: kind, path: path)))
        case .dropResult(let dropID, let outcome, let announcement):
            guard let outcome = DropResult.Outcome(rawValue: outcome) else { return }
            applicationEffectSink(.dropResult(DropResult(dropID: dropID, outcome: outcome, announcement: announcement)))
        case .assetPut(let sha256, let totalBytes, let offset, let mediaType, let data):
            guiState.assetThumbnailCache.putChunk(
                sha256: sha256,
                totalBytes: totalBytes,
                offset: offset,
                mediaType: mediaType,
                data: data
            )
        case .assetRelease(let sha256):
            guiState.assetThumbnailCache.release(sha256: sha256)
        case .inlineObjectAssets(let windowID, let entries):
            guiState.assetThumbnailCache.setBindings(
                windowID: windowID,
                entries: entries.map {
                    InlineObjectAssetMetadata(
                        objectID: $0.objectID,
                        sha256: $0.sha256,
                        mediaType: $0.mediaType,
                        byteSize: $0.byteSize,
                        filename: $0.filename
                    )
                }
            )
        case .inlineObjectPreview(let windowID, let objectID):
            applicationEffectSink(.inlineObjectPreview(windowID: windowID, objectID: objectID))
        case .messageImages(let surface, let entries):
            guard let target = MessageImageSurface(rawValue: surface) else { return }
            guiState.assetThumbnailCache.setMessageImages(
                surface: target,
                entries: entries.map { entry in
                    (
                        messageID: entry.messageID,
                        images: entry.images.map {
                            MessageImageAttachment(
                                startByte: $0.startByte,
                                endByte: $0.endByte,
                                label: $0.label,
                                filename: $0.filename,
                                mediaType: $0.mediaType,
                                byteSize: $0.byteSize,
                                sha256: $0.sha256,
                                available: $0.available
                            )
                        }
                    )
                }
            )
        }
    }

    // MARK: - View-driven FrameState mutations

    /// Applies a view-derived viewport resize. The cell-grid dimensions depend on
    /// the NSView's pixel size and font metrics, which the BEAM cannot know, so
    /// the trigger is an AppKit event (font change, window resize, line-spacing
    /// change) rather than a protocol opcode. Routing it here keeps
    /// `CommandDispatcher` the single writer to `FrameState`: every mutation has
    /// one place to add logging, ordering checks, or BEAM coordination. The view
    /// still sends the `sendResize`/`sendReady` event itself, since that is a
    /// view-to-BEAM event, not state.
    package func applyViewportResize(newCols: UInt16, newRows: UInt16) {
        frameState.resize(newCols: newCols, newRows: newRows)
    }

    /// Previews Help only when no higher-priority picker or completion covers it.
    func previewAgentHelpNavigation(_ event: NSEvent, in window: NSWindow?) {
        guard !guiState.pickerState.visible, guiState.completionState.content == nil else { return }
        guiState.agentHelpState.previewNavigation(event, in: window)
    }

    /// Applies a zero-latency local file-tree navigation preview when the BEAM marks the current tree model as eligible.
    /// The key still goes to the BEAM; this only moves the transient selection highlight until the next authoritative file-tree payload reconciles it.
    @discardableResult
    package func previewFileTreeNavigation(codepoint: UInt32, modifiers: UInt8) -> Bool {
        guard modifiers == 0, !guiState.agentHelpState.visible else { return false }

        let delta: Int
        switch codepoint {
        case FileTreeNavigationCodepoints.downKey, FileTreeNavigationCodepoints.downArrow:
            delta = 1
        case FileTreeNavigationCodepoints.upKey, FileTreeNavigationCodepoints.upArrow:
            delta = -1
        default:
            return false
        }
        return guiState.fileTreeState.previewNavigation(delta: delta)
    }

    @discardableResult
    package func previewCompletionNavigation(codepoint: UInt32, modifiers: UInt8) -> Bool {
        let delta: Int
        if modifiers == CompletionNavigationCodepoints.ctrlModifier {
            switch codepoint {
            case CompletionNavigationCodepoints.ctrlN:
                delta = 1
            case CompletionNavigationCodepoints.ctrlP:
                delta = -1
            default:
                return false
            }
        } else if modifiers == 0 {
            switch codepoint {
            case CompletionNavigationCodepoints.downArrow:
                delta = 1
            case CompletionNavigationCodepoints.upArrow:
                delta = -1
            default:
                return false
            }
        } else {
            return false
        }
        return guiState.completionState.previewNavigation(delta: delta)
    }

    /// Moves the local picker highlight for a key press that is also sent to the BEAM.
    /// It moves only for a key the BEAM listed as picker movement, so the preview cannot disagree with the picker keymap scope: every other key edits the query or runs another command there.
    @discardableResult
    package func previewPickerNavigation(codepoint: UInt32, modifiers: UInt8, sequence: UInt32) -> Bool {
        guiState.pickerState.previewNavigation(codepoint: codepoint, modifiers: modifiers, sequence: sequence)
    }

    // MARK: - Local presentation

    enum TransformKind {
        case offset
        case identity
    }

    private func shouldResetScrollPresentation(previous: CommittedWindow?, next: CommittedWindow) -> Bool {
        if next.scrollPresentation?.resetRequired == true { return true }
        guard let prev = previous?.scrollPresentation else { return false }
        guard let nextPres = next.scrollPresentation else { return true }
        if nextPres.isWrapped != prev.isWrapped { return true }
        if prev.canPanHorizontally, !nextPres.canPanHorizontally { return true }
        if nextPres.scrollSeq > prev.scrollSeq { return true }
        if nextPres.scrollSeq < prev.scrollSeq { return !nextPres.isSameAnchorKey(as: prev) }
        if nextPres.authoritativeScrollSeq > prev.authoritativeScrollSeq { return true }
        return false
    }

    func discardLocalPresentation(_ kind: TransformKind, windowId: UInt16 = 0) {
        switch kind {
        case .offset:
            applicationEffectSink(.scrollPresentationReset(windowID: windowId))
        case .identity:
            break
        }
    }

    private func replay(_ effect: CommitEffect) {
        switch effect {
        case .application(let applicationEffect):
            applicationEffectSink(applicationEffect)
        case .nativeFocus(let owner, let changed):
            editorFocusPolicy?.reconcileFocusOwner(owner, changed: changed)
        case .warningLog(let message):
            PortLogger.warn(message)
        }
    }

    // MARK: - Clipboard

    private func handleClipboardWrite(target: UInt8, text: String) {
        let pasteboard: NSPasteboard
        if target == 1 {
            pasteboard = NSPasteboard(name: .find)
        } else {
            pasteboard = NSPasteboard.general
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

}

private extension MingaCoreEffect {
    var isExtensionRuntime: Bool {
        if case .extensionRuntime = self { return true }
        return false
    }

    var isRegisteredFont: Bool {
        if case .registerFont = self { return true }
        return false
    }
}

private extension Array where Element == MingaCoreEffect {
    /// The last window background among these effects.
    var lastWindowBackground: UInt32? {
        for effect in reversed() {
            if case .windowBackground(let rgb) = effect { return rgb }
        }
        return nil
    }
}

// MARK: - Status bar from the chrome snapshot

extension CommandDispatcher {
    /// Shows the status bar a published snapshot holds, and its consequences: the echo-line notice, the line count, the VoiceOver mode announcement and the Dock badge.
    private func apply(_ update: StatusBarUpdate, effects: inout [CommitEffect]) {
        guiState.statusBarState.update(from: update)
        guiState.feedbackState.update(message: update.message)
        frameState.totalLineCount = update.lineCount
        if update.mode != lastMode {
            lastMode = update.mode
            effects.append(.application(.accessibilityModeChanged(guiState.statusBarState.modeName)))
        }
        if update.needsYouCount != lastNeedsYouCount {
            lastNeedsYouCount = update.needsYouCount
            effects.append(.application(.needsYouCountChanged(update.needsYouCount)))
        }
    }
}

private extension StatusBarUpdate {
    /// The status bar the snapshot holds, as Swift's retired `gui_status_bar` decoder handed it over; with none (a keyframe that sent none), the status bar a fresh connection starts with.
    init(_ bar: MingaStatusBar?) {
        guard let bar else {
            self.init(
                contentKind: 0, mode: 0, cursorLine: 1, cursorCol: 1, lineCount: 1, flags: 0, lspStatus: 0,
                gitBranch: "", message: "", filetype: "", errorCount: 0, warningCount: 0, modelName: "",
                messageCount: 0, sessionStatus: 0, infoCount: 0, hintCount: 0, macroRecording: 0, parserStatus: 0,
                agentStatus: 0, gitAdded: 0, gitModified: 0, gitDeleted: 0, icon: "", iconColorR: 0, iconColorG: 0,
                iconColorB: 0, filename: "", backgroundSubagentCount: 0, backgroundSubagentLabel: ""
            )
            return
        }
        func segments(_ segments: [MingaModelineSegment]) -> [Wire.StatusBarSegment] {
            segments.enumerated().map { index, segment in
                Wire.StatusBarSegment(
                    id: index, kind: segment.name, text: segment.text, fgColor: segment.fg, bgColor: segment.bg,
                    attrs: segment.attrs, command: segment.target, drop: segment.drop,
                    compact: segment.hasCompact ? segment.compact : nil, state: SpineState(wire: segment.state),
                    key: segment.key, label: segment.label, icon: segment.icon, detail: segment.detail
                )
            }
        }
        var right = bar.modeline.map { segments($0.right) } ?? []
        // The BEAM sends the overflow control's shortcut as a reserved last segment that is not a fact to draw.
        var inspectionKey = ""
        if let control = right.last, control.kind == "modeline_inspection", control.text.isEmpty, control.command == "inspect_modeline" {
            inspectionKey = control.key
            right.removeLast()
        }
        // The core refuses a freshness the protocol does not name, and a conflict without a review naming a generation and an item.
        let review = bar.review.flatMap { review in
            Review.Freshness(rawValue: review.freshness).map { freshness in
                Review(
                    path: review.path, freshness: freshness, generation: review.generation, itemID: review.itemID,
                    conflictIndex: bar.reviewConflictIndex,
                    keepMineKey: bar.reviewConflictIndex == nil ? "" : bar.reviewConflictKeys?.keepMine ?? "",
                    useAgentKey: bar.reviewConflictIndex == nil ? "" : bar.reviewConflictKeys?.useAgent ?? ""
                )
            }
        }
        self.init(
            contentKind: bar.contentKind, mode: bar.mode,
            cursorLine: bar.cursorLine, cursorCol: bar.cursorCol, lineCount: bar.lineCount,
            flags: bar.flags, lspStatus: bar.lspStatus, gitBranch: bar.gitBranch,
            message: bar.message, filetype: bar.filetype,
            errorCount: bar.errorCount, warningCount: bar.warningCount,
            modelName: bar.agent?.session?.modelName ?? "", messageCount: bar.agent?.session?.messageCount ?? 0,
            sessionStatus: bar.agent?.session?.sessionStatus ?? 0,
            infoCount: bar.infoCount, hintCount: bar.hintCount, macroRecording: bar.macroRegister,
            parserStatus: bar.parserStatus, agentStatus: bar.agent?.agentStatus ?? 0,
            activeToolName: bar.agent?.activeToolName ?? "",
            gitAdded: bar.gitAdded, gitModified: bar.gitModified, gitDeleted: bar.gitDeleted,
            icon: bar.fileIcon,
            iconColorR: UInt8(truncatingIfNeeded: bar.fileIconColor >> 16),
            iconColorG: UInt8(truncatingIfNeeded: bar.fileIconColor >> 8),
            iconColorB: UInt8(truncatingIfNeeded: bar.fileIconColor),
            filename: bar.filename,
            backgroundSubagentCount: bar.agent?.backgroundCount ?? 0,
            backgroundSubagentLabel: bar.agent?.backgroundLabel ?? "",
            indent: bar.indent.map { IndentInfo(kind: $0.type, size: $0.size) } ?? IndentInfo(kind: 0, size: 2),
            modelineSegmentsPresent: bar.modeline != nil,
            modelineLeftSegments: bar.modeline.map { segments($0.left) } ?? [],
            modelineRightSegments: right,
            modelineInspectionKey: inspectionKey,
            selection: SelectionInfo(mode: bar.selectionMode, size: bar.selectionSize),
            pendingKeys: bar.pendingKeys,
            review: review,
            messageActions: bar.messageActions.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) },
            needsYouCount: Int(bar.needsYouCount ?? 0)
        )
    }
}

// MARK: - Chrome surfaces prepared from the chrome snapshot

/// The chrome surfaces one frame changed, each as the Sendable value its state takes, prepared from the core's chrome snapshot by nonisolated code (#5804). A surface is prepared only when the snapshot holds a command the previously published one does not share, which is exactly when a frame sent it, so a nil field leaves the surface alone. A doubly optional field holds nil inside when the frame left that surface out, which hides it.
struct PreparedChrome: Sendable {
    var statusBar: StatusBarUpdate?
    var subagentPeek: Wire.SubagentPeek?
    var subagentPeekDetails: Wire.SubagentPeek.Details??
    var whichKey: Wire.WhichKey??
    var picker: PickerProjection??
    var pickerPreview: [Wire.PickerPreviewLine]??
    var pickerSelection: MingaPickerSelection?
    var actMenu: Wire.ActMenu??
    var minibuffer: MinibufferProjection??
    var tasksDrawer: Wire.TasksDrawer?
    var agentQueue: Wire.AgentQueue??
    var agentHelp: [Wire.HelpGroup]??
    var conversationPlacement: GUICellRect??
    var completion: CompletionPopupProjection??
    var completionSelection: CompletionSelectionProjection?
    var hoverCard: Wire.PopoverCard??
    var signatureHelpCard: Wire.PopoverCard??
    var floatPopupCard: Wire.PopoverCard??
    var mcpStatusCard: Wire.PopoverCard??
    var fileTree: FileTreeProjection?
    var fileTreeSelection: FileTreeSelectionProjection?
    var diagnosticsDrawer: StructuredListProjection??
    var quickfixDrawer: StructuredListProjection??
    var outputDrawer: StructuredListProjection??
    var installOutputDrawer: StructuredListProjection??
    var snapshotDrawer: StructuredListProjection??
    var observatoryList: StructuredListProjection??
    var editTimelineList: StructuredListProjection??
    var extensionSidebars: [StructuredListProjection]?
    var notifications: [Wire.EditorNotification]?
    var emptyState: EmptyStateProjection??
    var newProjectModal: NewProjectModalSnapshot??
    var onboarding: OnboardingSnapshot??
    var configState: Wire.ConfigState?
    var menuBar: [Wire.MenuBarItem]?
    var extensionOverlay: [Wire.ExtensionOverlayEntry]?
    var extensionPanelCards: [Wire.PopoverCard]?
    var searchState: MingaSearchState?
    var focusOwner: Wire.FocusOwner?

    /// The surfaces `chrome` changed since the presentation `base` published.
    nonisolated static func prepare(_ chrome: MingaChromeSnapshot, after base: PresentationBase) -> PreparedChrome {
        let previous = base.chrome
        var out = PreparedChrome()
        if !chrome.hasSameStatusBar(as: previous) { out.statusBar = StatusBarUpdate(chrome.statusBar) }
        if !chrome.hasSameSubagentPeek(as: previous) { out.subagentPeek = Wire.SubagentPeek.projected(from: chrome) }
        if !chrome.hasSameSubagentPeekDetails(as: previous) { out.subagentPeekDetails = .some(Wire.SubagentPeek.Details.projected(from: chrome)) }
        // Keyboard overlays.
        if !chrome.hasSameWhichKey(as: previous) { out.whichKey = .some(chrome.whichKey.map(Wire.WhichKey.init)) }
        if !chrome.hasSamePicker(as: previous) { out.picker = .some(chrome.picker.map(PickerProjection.init)) }
        if !chrome.hasSamePickerPreview(as: previous) {
            out.pickerPreview = .some(chrome.pickerPreview.map { lines in
                lines.map { line in line.map { Wire.PickerPreviewSegment(fgColor: $0.fg, bold: $0.bold, text: $0.text) } }
            })
        }
        if !chrome.hasSamePickerSelection(as: previous) { out.pickerSelection = chrome.pickerSelection }
        if !chrome.hasSameActMenu(as: previous) { out.actMenu = .some(chrome.actMenu.flatMap(Wire.ActMenu.init)) }
        if !chrome.hasSameMinibuffer(as: previous) { out.minibuffer = .some(chrome.minibuffer.map(MinibufferProjection.init)) }
        // Agent-workflow surfaces.
        if !chrome.hasSameTasksDrawer(as: previous) { out.tasksDrawer = Wire.TasksDrawer.projected(from: chrome) }
        if !chrome.hasSameAgentQueue(as: previous) { out.agentQueue = .some(Wire.AgentQueue.projected(from: chrome)) }
        if !chrome.hasSameAgentHelp(as: previous) { out.agentHelp = .some(Wire.HelpGroup.projected(from: chrome)) }
        if !chrome.hasSameSurfaceLayout(as: previous) { out.conversationPlacement = .some(GUICellRect.conversationPlacement(from: chrome)) }
        // Editor popups.
        if !chrome.hasSameCompletion(as: previous) { out.completion = .some(CompletionPopupProjection.projected(from: chrome)) }
        if !chrome.hasSameCompletionSelection(as: previous) { out.completionSelection = CompletionSelectionProjection.projected(from: chrome) }
        if !chrome.hasSamePopoverCard(for: Wire.PopoverCardSurface.hover.rawValue, cardID: 0, as: previous) {
            out.hoverCard = .some(Wire.PopoverCard.projected(surface: .hover, from: chrome))
        }
        if !chrome.hasSamePopoverCard(for: Wire.PopoverCardSurface.signatureHelp.rawValue, cardID: 0, as: previous) {
            out.signatureHelpCard = .some(Wire.PopoverCard.projected(surface: .signatureHelp, from: chrome))
        }
        if !chrome.hasSamePopoverCard(for: Wire.PopoverCardSurface.floatPopup.rawValue, cardID: 0, as: previous) {
            out.floatPopupCard = .some(Wire.PopoverCard.projected(surface: .floatPopup, from: chrome))
        }
        if !chrome.hasSamePopoverCard(for: Wire.PopoverCardSurface.mcpStatus.rawValue, cardID: 0, as: previous) {
            out.mcpStatusCard = .some(Wire.PopoverCard.projected(surface: .mcpStatus, from: chrome))
        }
        // Sidebar surfaces.
        if !chrome.hasSameFileTree(as: previous) { out.fileTree = FileTreeProjection.projected(from: chrome) }
        if !chrome.hasSameFileTreeSelection(as: previous) { out.fileTreeSelection = FileTreeSelectionProjection.projected(from: chrome) }
        // List drawers, sidebars, and strips: rows are read lazily only when a frame changed them.
        if !chrome.hasSameStructuredList(for: Wire.StructuredListSurface.diagnostics.rawValue, as: previous) {
            out.diagnosticsDrawer = .some(StructuredListProjection.projected(surface: .diagnostics, from: chrome, previous: previous))
        }
        if !chrome.hasSameStructuredList(for: Wire.StructuredListSurface.quickfix.rawValue, as: previous) {
            out.quickfixDrawer = .some(StructuredListProjection.projected(surface: .quickfix, from: chrome, previous: previous))
        }
        if !chrome.hasSameStructuredList(for: Wire.StructuredListSurface.output.rawValue, as: previous) {
            out.outputDrawer = .some(StructuredListProjection.projected(surface: .output, from: chrome, previous: previous))
        }
        if !chrome.hasSameStructuredList(for: Wire.StructuredListSurface.installOutput.rawValue, as: previous) {
            out.installOutputDrawer = .some(StructuredListProjection.projected(surface: .installOutput, from: chrome, previous: previous))
        }
        if !chrome.hasSameStructuredList(for: Wire.StructuredListSurface.snapshotDrawer.rawValue, as: previous) {
            out.snapshotDrawer = .some(StructuredListProjection.projected(surface: .snapshotDrawer, from: chrome, previous: previous))
        }
        if !chrome.hasSameStructuredList(for: Wire.StructuredListSurface.observatory.rawValue, as: previous) {
            out.observatoryList = .some(StructuredListProjection.projected(surface: .observatory, from: chrome, previous: previous))
        }
        if !chrome.hasSameStructuredList(for: Wire.StructuredListSurface.editTimeline.rawValue, as: previous) {
            out.editTimelineList = .some(StructuredListProjection.projected(surface: .editTimeline, from: chrome, previous: previous))
        }
        if !chrome.hasSameStructuredLists(for: Wire.StructuredListSurface.extensionSidebar.rawValue, as: previous) {
            out.extensionSidebars = StructuredListProjection.projectedAll(surface: .extensionSidebar, from: chrome, previous: previous)
        }
        // Shell chrome.
        if !chrome.hasSameNotifications(as: previous) { out.notifications = Wire.EditorNotification.projected(from: chrome) }
        if !chrome.hasSameEmptyState(as: previous) { out.emptyState = .some(EmptyStateProjection.projected(from: chrome)) }
        if !chrome.hasSameNewProjectModal(as: previous) {
            out.newProjectModal = .some(chrome.newProjectModal.map(NewProjectModalSnapshot.init))
        }
        if !chrome.hasSameOnboarding(as: previous) {
            out.onboarding = .some(chrome.onboarding.map(OnboardingSnapshot.init))
        }
        if !chrome.hasSameConfigState(as: previous) { out.configState = Wire.ConfigState.projected(from: chrome) }
        if !chrome.hasSameMenuBar(as: previous) { out.menuBar = Wire.MenuBarItem.projected(from: chrome) }
        // Extension chrome.
        if !chrome.hasSameExtensionOverlay(as: previous) { out.extensionOverlay = Wire.ExtensionOverlayEntry.projected(from: chrome) }
        if !chrome.hasSamePopoverCards(for: Wire.PopoverCardSurface.extensionPanel.rawValue, as: previous) {
            out.extensionPanelCards = Wire.PopoverCard.projectedAll(surface: .extensionPanel, from: chrome)
        }
        if !chrome.hasSameSearchState(as: previous) { out.searchState = chrome.searchState }
        if !chrome.hasSameFocusOwner(as: previous), let owner = chrome.focusOwner {
            out.focusOwner = Wire.FocusOwner(responder: owner.responder, surface: owner.surface, windowID: owner.windowID, generation: owner.generation)
        }
        return out
    }

    /// Whether `chrome` holds a task review, agent help, agent queue, surface layout, project home or theme `previous` does not share: the core-owned surfaces drawn in the editor.
    nonisolated static func changesCoreEditorSurface(_ chrome: MingaChromeSnapshot, after previous: MingaChromeSnapshot?) -> Bool {
        !chrome.hasSameTaskReview(as: previous) || !chrome.hasSameAgentHelp(as: previous)
            || !chrome.hasSameAgentQueue(as: previous) || !chrome.hasSameSurfaceLayout(as: previous)
            || !chrome.hasSameEmptyState(as: previous) || !chrome.hasSameTheme(as: previous)
    }
}

// MARK: - Keyboard overlays from the chrome snapshot

extension CommandDispatcher {
    /// Applies which-key, the picker with its preview and selection, the act menu and the minibuffer the frame sent, as prepared from the snapshot it publishes; a surface the snapshot no longer holds is hidden.
    private func applyKeyboardOverlays(_ chrome: PreparedChrome, impact: inout GUIFrameImpact) {
        if let whichKey = chrome.whichKey {
            if let whichKey {
                guiState.whichKeyState.update(whichKey)
            } else {
                guiState.whichKeyState.hide()
            }
            impact.formUnion(.windowOverlay)
        }
        if let picker = chrome.picker {
            if let picker {
                guiState.pickerState.update(picker)
            } else {
                guiState.pickerState.hide()
            }
            impact.formUnion(.windowOverlay)
        }
        if let preview = chrome.pickerPreview {
            if let preview {
                guiState.pickerState.updatePreview(lines: preview)
            } else {
                guiState.pickerState.clearPreview()
            }
            impact.formUnion(.windowOverlay)
        }
        if let selection = chrome.pickerSelection {
            guiState.pickerState.updateSelection(generation: selection.generation, selectedItemID: selection.selectedItemID)
            impact.formUnion(.windowOverlay)
        }
        if let menu = chrome.actMenu {
            if menu != nil { guiState.pickerState.discardNavigationPreview() }
            guiState.actMenuState.update(menu)
            impact.formUnion(.windowOverlay)
        }
        if let minibuffer = chrome.minibuffer {
            if let minibuffer {
                guiState.minibufferState.update(
                    visible: true, mode: minibuffer.mode, cursorPos: minibuffer.cursorPos,
                    prompt: minibuffer.prompt, input: minibuffer.input, context: minibuffer.context,
                    selectedIndex: minibuffer.selectedIndex, totalCandidates: minibuffer.totalCandidates,
                    generation: minibuffer.generation, rawCandidates: minibuffer.candidates
                )
            } else {
                guiState.minibufferState.hide()
            }
            impact.formUnion(.shell)
        }
    }
}

private extension Wire.WhichKey {
    init(_ panel: MingaWhichKeyPanel) {
        self.init(
            visible: true, path: panel.path,
            breadcrumb: panel.crumbs.map { Wire.WhichKeyCrumb(key: $0.key, label: $0.label, path: $0.path) },
            count: panel.count, countTone: Wire.WhichKeyCountTone(byte: panel.countTone),
            hints: panel.hints.map { Wire.WhichKeyHint(key: $0.key, label: $0.label) },
            entries: panel.entries.map {
                Wire.WhichKeyEntry(
                    kind: $0.kind, key: $0.key, codepoint: $0.codepoint, modifiers: $0.modifiers, label: $0.label,
                    section: $0.section, count: $0.count, countTone: Wire.WhichKeyCountTone(byte: $0.countTone),
                    platformKey: $0.platformKey, icon: $0.icon
                )
            }
        )
    }
}

private extension Wire.ActMenu {
    /// The core refuses an act menu whose role the protocol does not name, so this fails only for a role a newer core adds.
    init?(_ menu: MingaActMenu) {
        guard let role = Role(rawValue: menu.role) else { return nil }
        func row(_ row: MingaActMenuRow) -> Row {
            Row(id: row.id, key: row.key, label: row.label, hint: row.hint, detail: row.detail,
                section: row.section, destructive: row.destructive)
        }
        self.init(
            offerID: menu.offerID, role: role, anchorRow: menu.anchorRow, anchorColumn: menu.anchorColumn,
            selectedID: menu.selected, title: menu.title, query: menu.query,
            lead: menu.lead.map(row), rows: menu.rows.map(row), boundKeys: menu.boundKeys
        )
    }
}

/// The picker a chrome snapshot holds, as `PickerState` takes it, read on any thread.
struct PickerProjection: Sendable {
    let selectedIndex: UInt16
    let filteredCount: UInt16
    let totalCount: UInt16
    let title: String
    let query: String
    let hasPreview: Bool
    let items: [Wire.PickerItem]
    let modePrefix: String
    let loadStatus: Wire.PickerLoadStatus
    let queryGeneration: UInt32
    let acknowledgedQueryEditSeq: UInt32
    let activationGeneration: UInt32
    let listRevision: UInt32
    let empty: Wire.EmptyList?
    let listKeys: Bool
    let keys: [Wire.PickerKey]
    let enterSelects: Bool
    let hints: [Wire.KeyHint]
    let presentation: Wire.PickerPresentation
    let rowLayout: Wire.PickerRowLayout
    let labelStyle: Wire.PickerLabelStyle
    let placeholder: String
    let itemColumns: [Wire.PickerItemColumns]
    let groupNotices: [Wire.PickerGroupNotice]

    /// The picker as Swift's retired `gui_picker` decoder handed it over.
    nonisolated init(_ picker: MingaPicker) {
        loadStatus = switch picker.loadStatus {
        case 1: .loading
        case 2: .error(picker.loadMessage)
        default: .ready
        }
        selectedIndex = picker.selectedIndex
        filteredCount = picker.filteredCount
        totalCount = picker.totalCount
        title = picker.title
        query = picker.query
        hasPreview = picker.hasPreview
        items = picker.items.map {
            Wire.PickerItem(
                iconColor: $0.iconColor, flags: $0.flags, label: $0.label, description: $0.description,
                annotation: $0.annotation, matchPositions: $0.matchPositions, activationID: $0.activationID,
                status: $0.status, statusTone: Wire.PickerStatusTone(rawValue: $0.statusTone) ?? .absent,
                group: $0.group, subgroup: $0.subgroup
            )
        }
        modePrefix = picker.modePrefix
        queryGeneration = picker.queryGeneration
        acknowledgedQueryEditSeq = picker.acknowledgedQueryEditSeq
        activationGeneration = picker.activationGeneration
        listRevision = picker.listRevision
        empty = picker.empty.map { empty in
            Wire.EmptyList(
                glyph: empty.glyph, title: empty.title, why: empty.why, selected: empty.selected,
                actions: empty.actions.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) }
            )
        }
        listKeys = picker.listKeys
        keys = picker.keys.map { key in
            // `picker_key_preview`: 1 moves to the next row, 2 to the previous one, 3 completes the query.
            Wire.PickerKey(
                codepoint: key.codepoint, modifiers: key.modifiers,
                delta: key.preview == 1 ? 1 : key.preview == 2 ? -1 : 0, completesQuery: key.preview == 3
            )
        }
        enterSelects = picker.enterSelects
        hints = picker.hints.map { Wire.KeyHint(keys: $0.keys, word: $0.word) }
        presentation = Wire.PickerPresentation(rawValue: picker.presentation) ?? .popup
        rowLayout = Wire.PickerRowLayout(rawValue: picker.rowLayout) ?? .inline
        labelStyle = Wire.PickerLabelStyle(rawValue: picker.labelStyle) ?? .proportional
        placeholder = picker.placeholder.isEmpty ? "Filter…" : picker.placeholder
        itemColumns = picker.itemColumns.map {
            Wire.PickerItemColumns(
                itemIndex: $0.itemIndex, primary: $0.primary, secondary: $0.secondary, tertiary: $0.tertiary
            )
        }
        groupNotices = picker.groupNotices.map {
            Wire.PickerGroupNotice(
                group: $0.group, status: $0.status,
                statusTone: Wire.PickerStatusTone(rawValue: $0.statusTone) ?? .absent,
                message: $0.message
            )
        }
    }
}

private extension PickerState {
    /// Shows a prepared picker.
    func update(_ picker: PickerProjection) {
        update(
            visible: true, selectedIndex: picker.selectedIndex, filteredCount: picker.filteredCount,
            totalCount: picker.totalCount, title: picker.title, query: picker.query, hasPreview: picker.hasPreview,
            rawItems: picker.items, modePrefix: picker.modePrefix, loadStatus: picker.loadStatus,
            queryGeneration: picker.queryGeneration, acknowledgedQueryEditSeq: picker.acknowledgedQueryEditSeq,
            activationGeneration: picker.activationGeneration, listRevision: picker.listRevision, empty: picker.empty,
            listKeys: picker.listKeys, keys: picker.keys, enterSelects: picker.enterSelects, hints: picker.hints,
            presentation: picker.presentation, rowLayout: picker.rowLayout, labelStyle: picker.labelStyle,
            placeholder: picker.placeholder, itemColumns: picker.itemColumns, groupNotices: picker.groupNotices
        )
    }
}

/// The minibuffer a chrome snapshot holds, as `MinibufferState` takes it, read on any thread.
struct MinibufferProjection: Sendable {
    let mode: MinibufferMode
    let cursorPos: UInt16
    let prompt: String
    let input: String
    let context: String
    let selectedIndex: UInt16
    let totalCandidates: UInt16
    let generation: UInt32
    let candidates: [Wire.MinibufferCandidate]

    nonisolated init(_ minibuffer: MingaMinibuffer) {
        mode = MinibufferMode(rawValue: minibuffer.mode)
        cursorPos = minibuffer.cursorPos
        prompt = minibuffer.prompt
        input = minibuffer.input
        context = minibuffer.context
        selectedIndex = minibuffer.selectedIndex
        totalCandidates = minibuffer.totalCandidates
        generation = minibuffer.generation
        candidates = minibuffer.candidates.map {
            Wire.MinibufferCandidate(
                id: $0.id, matchScore: $0.matchScore, label: $0.label, description: $0.description,
                annotation: $0.annotation, matchPositions: $0.matchPositions
            )
        }
    }
}

// MARK: - Agent-workflow surfaces from the chrome snapshot

extension CommandDispatcher {
    /// Shows the tasks drawer, the agent queue, agent help and the conversation placement the frame sent, and hides a surface the snapshot no longer holds. Each value was prepared from the snapshot, so this only assigns it.
    private func applyAgentSurfaces(_ chrome: PreparedChrome, impact: inout GUIFrameImpact) {
        if let drawer = chrome.tasksDrawer {
            guiState.tasksDrawerState.update(drawer)
            impact.formUnion(.shell)
        }
        if let queue = chrome.agentQueue {
            guiState.agentQueueState.update(queue)
            impact.formUnion(.editor)
        }
        if let groups = chrome.agentHelp {
            guiState.agentHelpState.update(visible: groups != nil, groups: groups ?? [])
            impact.formUnion(.editor)
        }
        if let placement = chrome.conversationPlacement {
            guiState.agentChatState.placeConversation(placement)
            impact.formUnion(.editor)
        }
    }

    /// Shows the agent chat the frame sent, or hides it when that chat is hidden, with the pane target the same command carried. The chat was prepared from the snapshots, so this only assigns it.
    private func applyAgentChat(_ chat: AgentChatProjection?, impact: inout GUIFrameImpact, effects: inout [CommitEffect]) {
        let state = guiState.agentChatState
        let wasVisible = state.visible
        if let chat {
            state.update(
                visible: true, status: chat.status, model: chat.model,
                thinkingLevel: chat.thinkingLevel, prompt: chat.prompt, promptLineCount: chat.promptLineCount,
                promptCursorLine: chat.promptCursorLine, promptCursorCol: chat.promptCursorCol,
                promptMode: chat.promptMode, promptVisibleRows: chat.promptVisibleRows,
                promptCompletion: chat.promptCompletion,
                draftAttachmentCount: chat.draftAttachmentCount, draftAttachmentOffer: chat.draftAttachmentOffer,
                question: chat.question, stopTarget: chat.stopTarget, stopping: chat.stopping,
                promptPresentation: chat.promptPresentation, queueTarget: chat.queueTarget,
                lifecycle: chat.lifecycle, composerHints: chat.composerHints,
                continueTarget: chat.continueTarget, promptFocused: chat.promptFocused
            )
            state.setTitle(chat.title)
            state.setWorkingFolder(chat.workingFolder)
            state.setSendErrorRecovery(chat.sendErrorRecovery)
            state.setDraftAttachmentItems(chat.draftAttachmentItems)
            state.setContextUsage(chat.contextUsage)
            state.setModelRouting(chat.modelRouting)
            state.setPendingModelChange(chat.pendingModelChange)
            state.setThinkingOptions(chat.thinkingOptions)
            state.setPaneLabel(chat.paneLabel)
            state.setPaneTarget(chat.paneTarget)
            state.setReplyChrome(chat.replyChrome)
            state.setModelPill(chat.modelPill)
            state.setTranscriptFocus(
                entryID: chat.focusedEntryID,
                blockIndex: chat.focusedBlockIndex,
                railToggleEntryID: chat.railToggleEntryID,
                railToggleGen: chat.railToggleGen,
                scrollCmd: chat.scrollCmd,
                scrollGen: chat.scrollGen
            )
        } else {
            state.hide()
        }
        impact.formUnion([.shell, .editor])
        if state.visible != wasVisible {
            effects.append(.application(.agentChatVisibilityChanged(state.visible)))
        }
    }
}

/// The visible agent chat a conversation snapshot holds, as `AgentChatState` takes it, with the pane target the chrome holds.
struct AgentChatProjection: Sendable {
    let status: AgentStatus
    let model: String
    let thinkingLevel: String
    let prompt: String
    let promptLineCount: UInt8
    let promptCursorLine: UInt16
    let promptCursorCol: UInt16
    let promptMode: EditorMode
    let promptVisibleRows: UInt8
    let promptCompletion: Wire.PromptCompletion?
    let draftAttachmentCount: UInt8
    let draftAttachmentOffer: UInt64
    let question: AgentQuestionOffer?
    let stopTarget: AgentStopTarget?
    let stopping: Bool
    let promptPresentation: UInt64
    let queueTarget: AgentQueueTarget?
    let lifecycle: AgentChatLifecycle
    let composerHints: [AgentComposerHint]
    let continueTarget: AgentStopTarget?
    let promptFocused: Bool
    let title: String
    let contextUsage: AgentContextUsage?
    let modelRouting: AgentModelRouting?
    let pendingModelChange: String
    let thinkingOptions: [AgentThinkingOption]
    let paneLabel: AgentPaneLabel
    let paneTarget: AgentPaneTarget?
    let replyChrome: AgentChatReplyChrome
    let modelPill: String
    let workingFolder: AgentWorkingFolder?
    let sendErrorRecovery: AgentSendErrorRecovery?
    let draftAttachmentItems: [AgentDraftAttachmentItem]
    let focusedEntryID: UInt32
    let focusedBlockIndex: Int32
    let railToggleEntryID: UInt32
    let railToggleGen: UInt32
    let scrollCmd: UInt8
    let scrollGen: UInt32

    /// The chat `conversation` holds, or nil while it is hidden. The pane target is the one `chrome` holds for the same command; a window id of 0 names none.
    nonisolated static func projected(from conversation: MingaConversationSnapshot, chrome: MingaChromeSnapshot?) -> AgentChatProjection? {
        let chat = conversation.chat
        guard chat.visible else { return nil }
        return AgentChatProjection(
            status: AgentStatus(rawValue: chat.status), model: chat.model,
            thinkingLevel: chat.thinkingLevel, prompt: chat.prompt, promptLineCount: chat.promptLineCount,
            promptCursorLine: chat.promptCursorLine, promptCursorCol: chat.promptCursorCol,
            promptMode: EditorMode(rawValue: chat.promptVimMode), promptVisibleRows: chat.promptVisibleRows,
            promptCompletion: chat.completion.map(Wire.PromptCompletion.init),
            draftAttachmentCount: chat.draftAttachmentCount, draftAttachmentOffer: chat.draftAttachmentOffer,
            question: chat.question.map(AgentQuestionOffer.init),
            stopTarget: chat.stopTarget.map { AgentStopTarget($0, keyHint: chat.stopKeyHint.isEmpty ? nil : chat.stopKeyHint) },
            stopping: chat.stopping,
            promptPresentation: chat.promptPresentation,
            queueTarget: chat.queueTarget.map { AgentQueueTarget(turn: AgentStopTarget($0), sequence: $0.sequence) },
            lifecycle: AgentChatLifecycle(chat.lifecycle),
            composerHints: chat.composerHints.map { AgentComposerHint(keys: $0.first, action: $0.second) },
            continueTarget: chat.continueTarget.map { AgentStopTarget($0) }, promptFocused: chat.inputFocused,
            title: chat.title,
            contextUsage: chat.contextUsage.map { AgentContextUsage(label: $0.first, detail: $0.second) },
            modelRouting: chat.modelRouting.map { routing in
                AgentModelRouting(
                    routeLabel: routing.routeLabel,
                    credentialProfile: routing.credentialProfile,
                    capabilitiesLabel: routing.capabilitiesLabel,
                    contextPressurePercent: routing.contextPressurePercent,
                    contextPressureHigh: routing.contextPressureHigh,
                    sessionDetailsHint: routing.sessionDetailsHint
                )
            },
            pendingModelChange: chat.pendingModelChange,
            thinkingOptions: chat.thinkingOptions.map { AgentThinkingOption(level: $0.first, label: $0.second) },
            paneLabel: AgentPaneLabel(wire: chat.paneLabel),
            paneTarget: chrome?.agentPaneTarget.flatMap { target in
                target.windowID > 0 ? AgentPaneTarget(windowID: target.windowID, generation: target.generation) : nil
            },
            replyChrome: AgentChatReplyChrome(
                sessionStartedAtUnixMs: chat.sessionStartedAtUnixMs == 0 ? nil : chat.sessionStartedAtUnixMs,
                reviewKey: chat.replyReviewKey.isEmpty ? nil : chat.replyReviewKey
            ),
            modelPill: chat.modelPill,
            workingFolder: chat.workingFolder.map { folder in
                AgentWorkingFolder(
                    kind: AgentWorkingFolder.Kind(wire: folder.kind),
                    label: folder.label,
                    path: folder.path,
                    detail: folder.detail,
                    canMove: folder.canMove,
                    remoteHost: folder.remoteHost,
                    remoteStatus: AgentWorkingFolder.RemoteStatus(wire: folder.remoteStatus)
                )
            },
            sendErrorRecovery: chat.sendErrorRecovery.flatMap { recovery in
                AgentSendErrorRecovery.Kind(wire: recovery.kind).map { kind in
                    AgentSendErrorRecovery(
                        messageID: recovery.messageID,
                        offer: recovery.offer,
                        kind: kind,
                        actionLabel: recovery.actionLabel,
                        pending: recovery.pending
                    )
                }
            },
            draftAttachmentItems: chat.draftAttachmentItems.compactMap { item in
                AgentDraftAttachmentItem.Kind(wire: item.kind).map { kind in
                    AgentDraftAttachmentItem(
                        rowID: item.rowID,
                        kind: kind,
                        label: item.label,
                        byteSize: item.byteSize
                    )
                }
            },
            focusedEntryID: chat.focusedEntryID,
            focusedBlockIndex: chat.focusedBlockIndex,
            railToggleEntryID: chat.railToggleEntryID,
            railToggleGen: chat.railToggleGen,
            scrollCmd: chat.scrollCmd,
            scrollGen: chat.scrollGen
        )
    }
}

// MARK: - Nonisolated projections of the chrome snapshot
//
// Each turns the core's snapshot into a Sendable Swift value without touching main-actor state, so it can run on any thread.

extension Wire.TaskReviewDocument {
    /// The document for `chrome`'s open review, or nil when it holds none. `previous` is the committed document when `chrome` keeps its nodes, so a metadata update reuses their index. `unshown` explains an open review the document cannot index; the core accepts none it can name, so this is a diagnostic.
    nonisolated static func projected(
        from chrome: MingaChromeSnapshot, reusing previous: Wire.TaskReviewDocument?
    ) -> (document: Wire.TaskReviewDocument?, unshown: String?) {
        guard let review = chrome.taskReview else { return (nil, nil) }
        func update(replacing: Bool) -> Wire.TaskReview {
            Wire.TaskReview(
                windowID: review.windowID, generation: review.generation, offer: review.offer,
                selectedLine: review.selectedLine == .max ? nil : review.selectedLine,
                closedGroups: Set(review.closedGroups), replaceNodes: replacing,
                nodes: replacing ? chrome.taskReviewNodes.compactMap(Wire.TaskReview.Node.init) : []
            )
        }
        if let document = previous.flatMap({ Wire.TaskReviewDocument(update: update(replacing: false), previous: $0) }) {
            return (document, nil)
        }
        if let document = Wire.TaskReviewDocument(update: update(replacing: true), previous: nil) {
            return (document, nil)
        }
        // The core refuses a close it cannot take, nodes sharing a line or an id, and a kind or role it does not name, and a metadata update the committed nodes cannot take is rebuilt from the core's nodes above, so only a size that overflows the document's tally remains.
        return (nil, "task review \(review.generation) for window \(review.windowID) is not shown: its nodes overflow the document's size tally")
    }
}

extension Wire.TasksDrawer {
    /// The drawer `chrome` holds, or the hidden drawer.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> Wire.TasksDrawer {
        chrome.tasksDrawer.map(Wire.TasksDrawer.init) ?? .hidden
    }
}

extension Wire.AgentQueue {
    /// The open queue `chrome` holds, or nil.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> Wire.AgentQueue? {
        chrome.agentQueue.flatMap(Wire.AgentQueue.init)
    }
}

extension Wire.HelpGroup {
    /// The agent help groups `chrome` holds, or nil when help is closed.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> [Wire.HelpGroup]? {
        chrome.agentHelp?.map { group in
            Wire.HelpGroup(title: group.title, bindings: group.bindings.map { (key: $0.key, description: $0.description) })
        }
    }
}

extension GUICellRect {
    /// The surface registry's id for the conversation content.
    private nonisolated static let conversationSurfaceID: UInt16 = 4

    /// Where `chrome`'s surface layout places the conversation: the last placement for it wins, and nil when the layout places none.
    nonisolated static func conversationPlacement(from chrome: MingaChromeSnapshot) -> GUICellRect? {
        chrome.surfaceLayout?.last { $0.surfaceID == conversationSurfaceID }.map {
            GUICellRect(row: $0.row, col: $0.col, width: $0.width, height: $0.height)
        }
    }
}

private extension Wire.TaskReview.Node {
    /// The node as the core holds it; the core refuses a kind or role the protocol does not name.
    init?(_ node: MingaTaskReviewNode) {
        guard let kind = Wire.TaskReview.Kind(rawValue: node.kind) else { return nil }
        let fields = node.fields.compactMap { field in
            Wire.TaskReview.Role(rawValue: field.role).map {
                Wire.TaskReview.Field(
                    role: $0, state: field.state, action: field.action,
                    firstByte: field.firstByte, lastByte: field.lastByte, text: field.text
                )
            }
        }
        guard fields.count == node.fields.count else { return nil }
        self.init(id: node.id, parentID: node.parentID, kind: kind, line: node.line, flags: node.flags, fields: fields)
    }
}

private extension Wire.TasksDrawer {
    /// The open drawer as Swift's retired `gui_tasks_drawer` decoder handed it over: a count in a state the design tokens do not name is left out, as is a row's state.
    init(_ drawer: MingaTasksDrawer) {
        let hint = { (hint: MingaTasksDrawerHint) in Hint(key: hint.key, label: hint.label) }
        self.init(
            visible: true, focused: drawer.focused != 0,
            name: drawer.name, title: drawer.title, note: drawer.note,
            counts: drawer.counts.compactMap { count in
                SpineState(wire: count.state).map { (state: $0, count: Int(count.count)) }
            },
            hints: drawer.hints.map(hint),
            rows: drawer.rows.map { row in
                Row(
                    id: row.id, depth: row.depth, isLastChild: row.flags & 0x01 != 0,
                    isSelected: row.flags & 0x02 != 0, state: SpineState(wire: row.state),
                    title: row.title, words: row.words, age: row.age,
                    detail: row.detail.map(\.text), actions: row.actions.map(hint),
                    approvalOffer: row.approvalOffer
                )
            },
            view: View(rawValue: drawer.view) ?? .list,
            viewTitle: drawer.viewTitle, viewLines: drawer.viewLines.map(\.text),
            viewLineNumbers: drawer.viewLines.map(\.number),
            viewOffset: Int(drawer.viewOffset), prompt: drawer.prompt,
            empty: drawer.empty.map { Wire.EmptyList($0) },
            keyOffer: drawer.keyOffer
        )
    }
}

private extension Wire.EmptyList {
    init(_ empty: MingaEmptyList) {
        self.init(
            glyph: empty.glyph, title: empty.title, why: empty.why, selected: empty.selected,
            actions: empty.actions.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) }
        )
    }
}

private extension Wire.AgentQueue {
    /// The open queue as Swift's retired `gui_agent_queue` decoder handed it over: no selection for id 0, and no empty state when its title is empty. The core refuses every action, kind and identity this could not name.
    init?(_ queue: MingaAgentQueue) {
        func rows(_ rows: [MingaAgentQueueRow]) -> [Row]? {
            let mapped = rows.compactMap { row -> Row? in
                guard let kind = Row.Kind(rawValue: row.kind) else { return nil }
                return Row(
                    identity: RowIdentity(id: row.id, revision: row.revision), kind: kind, label: row.label,
                    preview: row.preview, attachmentCount: row.attachmentCount, moreLines: row.moreLines,
                    sendNow: row.sendNow == 1, attachments: row.attachments
                )
            }
            return mapped.count == rows.count ? mapped : nil
        }
        let hints = queue.hints.compactMap { hint in Action(rawValue: hint.action).map { Hint(action: $0, key: hint.key, label: hint.label) } }
        guard hints.count == queue.hints.count, let pending = rows(queue.pending), let removed = rows(queue.removed) else { return nil }
        self.init(
            focused: queue.focused == 1, origin: Origin(workspaceID: queue.workspaceID, recordID: queue.recordID),
            title: queue.title, summary: queue.summary, removedNote: queue.removedNote,
            selectedID: queue.selectedID == 0 ? nil : queue.selectedID, hints: hints, pending: pending,
            removed: removed, empty: queue.empty.title.isEmpty ? nil : Wire.EmptyList(queue.empty)
        )
    }
}

// MARK: - Editor popups from the chrome snapshot

extension CommandDispatcher {
    /// Shows completion, the hover popup with its offer, signature help and the float popup the frame sent, and hides a popup the snapshot no longer holds. A completion selection is reconciled once per selection command, whether or not it landed, so a stale one discards the local navigation preview as the Swift-decoded selection did. Each value was prepared from the snapshot, so this only assigns it.
    private func applyEditorPopups(_ chrome: PreparedChrome, impact: inout GUIFrameImpact) {
        if let completion = chrome.completion {
            if let completion {
                guiState.completionState.update(
                    visible: true, anchorRow: completion.anchorRow, anchorCol: completion.anchorCol,
                    selectedIndex: completion.selectedIndex, selectedItemID: completion.selectedItemID,
                    rawItems: completion.items, documentation: completion.documentation,
                    totalCount: completion.totalCount, matchedCount: completion.matchedCount,
                    incomplete: completion.incomplete, generation: completion.generation
                )
            } else {
                guiState.completionState.hide()
            }
            impact.formUnion(.editorOverlay)
        }
        if let selection = chrome.completionSelection {
            guiState.completionState.updateSelection(
                generation: selection.generation, selectedItemID: selection.selectedItemID,
                documentation: selection.documentation
            )
            impact.formUnion(.editorOverlay)
        }
        if let hover = chrome.hoverCard {
            if let hover {
                guiState.hoverCardState.update(hover)
            } else {
                guiState.hoverCardState.hide()
            }
            impact.formUnion(.editorOverlay)
        }
        if let help = chrome.signatureHelpCard {
            if let help {
                guiState.signatureHelpCardState.update(help)
            } else {
                guiState.signatureHelpCardState.hide()
            }
            impact.formUnion(.editorOverlay)
        }
        if let popup = chrome.floatPopupCard {
            if let popup {
                guiState.floatPopupCardState.update(popup)
            } else {
                guiState.floatPopupCardState.hide()
            }
            impact.formUnion(.windowOverlay)
        }
        if let mcp = chrome.mcpStatusCard {
            if let mcp {
                guiState.mcpStatusCardState.update(mcp)
            } else {
                guiState.mcpStatusCardState.hide()
            }
            impact.formUnion(.shell)
        }
    }
}

/// The open completion a chrome snapshot holds, with the selection merged into it, as `CompletionState` takes it.
struct CompletionPopupProjection: Sendable {
    let anchorRow: UInt16
    let anchorCol: UInt16
    let selectedIndex: UInt16
    let selectedItemID: String
    let items: [Wire.CompletionItem]
    let documentation: [Wire.HoverLine]
    let totalCount: UInt32
    let matchedCount: UInt32
    let incomplete: Bool
    let generation: UInt32

    /// The completion `chrome` holds, or nil while it is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> CompletionPopupProjection? {
        chrome.completion.map { completion in
            CompletionPopupProjection(
                anchorRow: completion.anchorRow, anchorCol: completion.anchorCol,
                selectedIndex: completion.selectedOffset, selectedItemID: completion.selectedItemID,
                items: completion.items.map(Wire.CompletionItem.init),
                documentation: completion.documentation.map(Wire.HoverLine.init),
                totalCount: completion.totalCount, matchedCount: completion.matchedCount,
                incomplete: completion.incomplete, generation: completion.generation
            )
        }
    }
}

/// The completion selection a chrome snapshot holds as it was sent, landed or not.
struct CompletionSelectionProjection: Sendable {
    let generation: UInt32
    let selectedItemID: String
    let documentation: [Wire.HoverLine]

    /// The selection sent since `chrome`'s completion command, or nil when none was.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> CompletionSelectionProjection? {
        chrome.completionSelection.map { selection in
            CompletionSelectionProjection(
                generation: selection.generation, selectedItemID: selection.selectedItemID,
                documentation: selection.documentation.map(Wire.HoverLine.init)
            )
        }
    }
}

extension Wire.PopoverCard {
    nonisolated static func projected(surface: Wire.PopoverCardSurface, from chrome: MingaChromeSnapshot) -> Wire.PopoverCard? {
        chrome.popoverCard(for: surface.rawValue, cardID: 0).map(Wire.PopoverCard.init)
    }

    nonisolated static func projectedAll(surface: Wire.PopoverCardSurface, from chrome: MingaChromeSnapshot) -> [Wire.PopoverCard] {
        chrome.popoverCards(for: surface.rawValue).map(Wire.PopoverCard.init)
    }

    nonisolated init(_ card: MingaPopoverCard) {
        self.init(
            surface: Wire.PopoverCardSurface(rawValue: card.surfaceID) ?? .hover,
            cardID: card.cardID,
            offer: card.offer,
            placement: Wire.PopoverPlacement(rawValue: card.placement) ?? .anchoredAbove,
            sizeHint: Wire.PopoverSize(rawValue: card.sizeHint) ?? .medium,
            extentKind: Wire.PopoverExtentKind(rawValue: card.extentKind) ?? .auto,
            extentValue: card.extentValue,
            anchorRow: card.anchorRow,
            anchorCol: card.anchorCol,
            focused: card.focused,
            flags: Wire.PopoverCardFlags(rawValue: card.flags),
            scrollOffset: card.scrollOffset,
            title: card.title,
            subtitle: card.subtitle,
            badge: card.badge,
            chromeAnchor: Wire.ChromeAnchor(rawValue: card.chromeAnchor) ?? .none,
            actions: card.actions.map {
                Wire.PopoverAction(
                    actionID: $0.actionID, label: $0.label, key: $0.key,
                    accessibilityLabel: $0.accessibilityLabel,
                    tone: Wire.PopoverTone(rawValue: $0.tone) ?? .none,
                    payload: $0.payload.map { Wire.PopoverAction.Payload(rowID: $0.rowID, auxID: $0.auxID, bytes: $0.bytes) }
                )
            },
            blocks: card.blocks.map {
                Wire.PopoverBlock(
                    kind: Wire.PopoverBlockKind(rawValue: $0.kind) ?? .paragraph,
                    tone: Wire.PopoverTone(rawValue: $0.tone) ?? .none,
                    flags: Wire.PopoverBlockFlags(rawValue: $0.flags),
                    level: $0.level, value: $0.value, id: $0.id,
                    label: $0.label, text: $0.text,
                    spans: $0.spans.map {
                        Wire.PopoverSpan(
                            tone: Wire.PopoverTone(rawValue: $0.tone) ?? .none,
                            flags: Wire.PopoverSpanFlags(rawValue: $0.flags),
                            linkID: $0.linkID, text: $0.text
                        )
                    },
                    cells: $0.cells
                )
            }
        )
    }
}

private extension Wire.CompletionItem {
    init(_ item: MingaCompletionItem) {
        self.init(
            kind: item.kind, label: item.label, detail: item.detail, id: item.id, source: item.source,
            matchRanges: item.matchRanges.map { Wire.CompletionMatchRange(start: $0.start, length: $0.length) }
        )
    }
}

private extension Wire.HoverLine {
    /// The line as Swift's retired rich-line decoder handed it over: a line type or style a newer core adds reads as text or plain, a syntax run carries its colour and flags, a link its id.
    init(_ line: MingaRichLine) {
        self.init(
            lineType: Wire.HoverLineType(rawValue: line.lineType) ?? .text,
            segments: line.segments.map { segment in
                let style = Wire.HoverStyle(rawValue: segment.style) ?? .plain
                let syntax = style == .syntaxHighlighted
                let link = style == .link || style == .selectedLink
                return Wire.HoverSegment(
                    style: style, fgColor: syntax ? segment.rgb : nil, flags: syntax ? segment.flags : 0,
                    text: segment.text, linkID: link ? segment.linkID : nil
                )
            }
        )
    }
}

// MARK: - Sidebar surfaces from the chrome snapshot

extension CommandDispatcher {
    /// Shows the file tree, git status, the sidebar host and the Observatory the frame sent, and hides a surface the snapshot no longer holds. A file tree selection is reconciled once per selection command, whether or not it landed, so a stale one discards the local navigation preview as the Swift-decoded selection did. Each value was prepared from the snapshot, so this only assigns it.
    private func applySidebarSurfaces(_ chrome: PreparedChrome, impact: inout GUIFrameImpact, effects: inout [CommitEffect]) {
        if let tree = chrome.fileTree {
            switch tree {
            case .shown(let tree):
                guiState.fileTreeState.update(
                    version: 4, generation: tree.generation, treeFlags: tree.treeFlags, selectedId: tree.selectedID, focused: tree.focused,
                    treeWidth: tree.treeWidth, rootPath: tree.rootPath, rootPathIsLossy: tree.rootPathIsLossy, rawEntries: tree.entries,
                    treeState: tree.treeState, errorReason: tree.errorReason, empty: tree.empty, closeHint: tree.closeHint
                )
            case .hidden(let rootPath, let rootPathIsLossy):
                guiState.fileTreeState.hide(rootPath: rootPath, rootPathIsLossy: rootPathIsLossy)
            }
            impact.formUnion(.shell)
        }
        if let selection = chrome.fileTreeSelection {
            guiState.fileTreeState.updateSelection(generation: selection.generation, selectedId: selection.selectedID, focused: selection.focused)
            impact.formUnion(.shell)
        }
    }
}

/// The file tree a chrome snapshot holds, as `FileTreeState` takes it: shown, or hidden with the project root a hidden tree keeps.
enum FileTreeProjection: Sendable {
    case shown(Shown)
    case hidden(rootPath: String, rootPathIsLossy: Bool)

    struct Shown: Sendable {
        let generation: UInt32
        let treeFlags: UInt8
        let selectedID: String
        let focused: Bool
        let treeWidth: UInt16
        let rootPath: String
        let rootPathIsLossy: Bool
        let entries: [Wire.FileTreeEntry]
        let treeState: UInt8
        let errorReason: String
        let empty: Wire.EmptyList?
        let closeHint: Wire.EmptyListAction?
    }

    /// The tree `chrome` holds; a tree no frame sent, or one in the hidden state, is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> FileTreeProjection {
        guard let tree = chrome.fileTree, tree.treeState != FileTreeVisibilityState.hidden.rawValue else {
            return .hidden(rootPath: chrome.fileTree?.root ?? "", rootPathIsLossy: chrome.fileTree?.rootIsLossy ?? false)
        }
        return .shown(Shown(
            generation: tree.generation, treeFlags: tree.treeFlags, selectedID: tree.selectedID, focused: tree.focused,
            treeWidth: tree.treeWidth, rootPath: tree.root, rootPathIsLossy: tree.rootIsLossy, entries: tree.rows.map(Wire.FileTreeEntry.init),
            treeState: tree.treeState, errorReason: tree.errorReason, empty: tree.empty.map(Wire.EmptyList.init),
            closeHint: tree.closeHint.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) }
        ))
    }
}

/// The file tree selection a chrome snapshot holds as it was sent, landed or not.
struct FileTreeSelectionProjection: Sendable {
    let generation: UInt32
    let selectedID: String
    let focused: Bool

    /// The selection sent since `chrome`'s file tree command, or nil when none was.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> FileTreeSelectionProjection? {
        chrome.fileTreeSelection.map { FileTreeSelectionProjection(generation: $0.generation, selectedID: $0.selectedID, focused: $0.focused) }
    }
}

private extension Wire.FileTreeEntry {
    /// The row as Swift's retired `gui_file_tree` decoder handed it over: its flag bits split out, any non-zero guide drawn, and its icon colour split into channels.
    init(_ row: MingaFileTreeRow) {
        self.init(
            pathHash: row.pathHash, id: row.id, path: row.path,
            isDir: row.rowFlags & 0x0001 != 0, isExpanded: row.rowFlags & 0x0002 != 0, isSelected: row.rowFlags & 0x0004 != 0,
            isFocused: row.rowFlags & 0x0008 != 0, isActive: row.rowFlags & 0x0010 != 0, isDirty: row.rowFlags & 0x0020 != 0,
            isEditing: row.rowFlags & 0x0040 != 0, isLastChild: row.rowFlags & 0x0080 != 0,
            depth: row.depth, gitStatus: row.gitStatus,
            diagnosticErrorCount: row.diagnosticErrorCount, diagnosticWarningCount: row.diagnosticWarningCount,
            diagnosticInfoCount: row.diagnosticInfoCount, diagnosticHintCount: row.diagnosticHintCount,
            guides: row.guides.map { $0 != 0 }, icon: row.icon,
            iconColorR: UInt8((row.iconColor >> 16) & 0xFF), iconColorG: UInt8((row.iconColor >> 8) & 0xFF), iconColorB: UInt8(row.iconColor & 0xFF),
            name: row.name, relPath: row.relPath, editingType: row.editingType, editingText: row.editingText,
            editingTextIsLossy: row.editingTextIsLossy, pathIsLossy: row.pathIsLossy,
            editingToken: row.editingToken, heatLevel: row.heatLevel
        )
    }
}

// MARK: - List drawers from the chrome snapshot

extension CommandDispatcher {
    /// Shows the extension overlays and panels the frame sent, and clears them when the snapshot no longer holds them. Each value was prepared from the snapshot, so this only assigns it.
    private func applyExtensionChrome(_ chrome: PreparedChrome, impact: inout GUIFrameImpact) {
        if let overlay = chrome.extensionOverlay {
            guiState.extensionOverlayState.update(overlay)
            impact.formUnion(.editorOverlay)
        }
        if let panels = chrome.extensionPanelCards {
            guiState.extensionPanelsState.update(panels)
            impact.formUnion([.shell, .windowOverlay])
        }
    }

    /// Applies the shell chrome the frame sent: notifications, the edit timeline, the project home, settings and the menu bar. Notifications, the timeline and the home clear when a keyframe leaves them out; settings and the menu bar keep their last value. Each value was prepared from the snapshot, so this only assigns it.
    private func applyShellChrome(_ chrome: PreparedChrome, impact: inout GUIFrameImpact) {
        if let notifications = chrome.notifications {
            guiState.notificationCenterState.update(rawNotifications: notifications)
            impact.formUnion(.windowOverlay)
        }
        if let home = chrome.emptyState {
            if let home {
                guiState.emptyStateState.update(snapshot: home.snapshot)
            } else {
                guiState.emptyStateState.hide()
            }
            impact.formUnion([.shell, .editor])
        }
        if let modal = chrome.newProjectModal {
            if let modal {
                guiState.newProjectModalState.update(snapshot: modal)
            } else {
                guiState.newProjectModalState.hide()
            }
            impact.formUnion(.windowOverlay)
        }
        if let onboarding = chrome.onboarding {
            if let onboarding {
                guiState.onboardingState.update(snapshot: onboarding)
            } else {
                guiState.onboardingState.hide()
            }
            impact.formUnion(.windowOverlay)
        }
        if let config = chrome.configState {
            guiState.settingsState.apply(configState: config)
        }
        if let items = chrome.menuBar {
            guiState.menuBarState.update(items)
        }
    }

    /// Shows the diagnostics, quickfix, output and install output drawers the frame sent, and hides a drawer the snapshot no longer holds. The core already kept or merged each drawer's rows; they are replaced only when a frame changed them.
    private func applyListDrawers(_ chrome: PreparedChrome, impact: inout GUIFrameImpact) {
        if let drawer = chrome.diagnosticsDrawer {
            let state = guiState.diagnosticsDrawerState
            if let drawer { state.update(drawer.list, rows: drawer.rows) } else { state.update(.hidden(surface: .diagnostics), rows: .empty) }
            impact.formUnion(.shell)
        }
        if let drawer = chrome.quickfixDrawer {
            let state = guiState.quickfixDrawerState
            if let drawer { state.update(drawer.list, rows: drawer.rows) } else { state.update(.hidden(surface: .quickfix), rows: .empty) }
            impact.formUnion(.shell)
        }
        if let drawer = chrome.outputDrawer {
            let state = guiState.outputDrawerState
            if let drawer { state.update(drawer.list, rows: drawer.rows) } else { state.hide() }
            impact.formUnion([.shell, .windowOverlay])
        }
        if let drawer = chrome.installOutputDrawer {
            let state = guiState.installOutputDrawerState
            if let drawer { state.update(drawer.list, rows: drawer.rows) } else { state.hide() }
            impact.formUnion(.shell)
        }
        if let drawer = chrome.snapshotDrawer {
            let state = guiState.snapshotDrawerState
            if let drawer {
                state.update(drawer.list, rows: drawer.rows, filterOffer: drawer.filterOffer)
            } else {
                state.hide()
            }
            impact.formUnion(.shell)
        }
        if let list = chrome.observatoryList {
            let state = guiState.observatoryListState
            if let list { state.update(list.list, rows: list.rows) } else { state.hide() }
            impact.formUnion(.shell)
        }
        if let list = chrome.editTimelineList {
            let state = guiState.editTimelineListState
            if let list { state.update(list.list, rows: list.rows) } else { state.hide() }
            impact.formUnion(.shell)
        }
        if let sidebars = chrome.extensionSidebars {
            guiState.extensionSidebarsState.update(sidebars.map { (list: $0.list, rows: $0.rows) })
            impact.formUnion(.shell)
        }
    }
}

/// Wraps a Rust core lazy row collection without leaking `MingaRustCore` into `MingaUI`.
private struct SnapshotStructuredListRows: StructuredListRowBacking, Sendable {
    let rows: MingaStructuredListRows

    var count: Int { rows.count }

    func isSameBacking(as other: any StructuredListRowBacking) -> Bool {
        guard let other = other as? SnapshotStructuredListRows else { return false }
        return rows.surfaceID == other.rows.surfaceID
            && rows.instanceID == other.rows.instanceID
            && rows.count == other.rows.count
            && rows.snapshot === other.rows.snapshot
    }

    func id(at index: Int) -> UInt64 {
        rows.id(at: index)
    }

    func row(at index: Int) -> Wire.StructuredListRow {
        let row = rows[index]
        return Wire.StructuredListRow(
            id: row.id,
            parentID: row.parentID,
            depth: row.depth,
            glyph: Wire.StructuredListGlyph(rawValue: row.glyph) ?? .none,
            tone: Wire.StructuredListTone(rawValue: row.tone) ?? .none,
            flags: Wire.StructuredListRowFlags(rawValue: row.flags),
            icon: row.icon,
            title: row.title,
            subtitle: row.subtitle,
            badge: row.badge,
            meta: row.meta,
            samples: row.samples.map { Float($0) / 65_535.0 },
            actions: row.actions.map {
                Wire.StructuredListControl(
                    kind: Wire.StructuredListControlKind(rawValue: $0.kind) ?? .rowAction,
                    key: $0.key, label: $0.label, value: $0.value, actionID: $0.actionID,
                    accessibilityLabel: $0.accessibilityLabel,
                    tone: Wire.StructuredListTone(rawValue: $0.tone) ?? .none,
                    flags: Wire.StructuredListControlFlags(rawValue: $0.flags)
                )
            }
        )
    }
}

/// One structured list surface a chrome snapshot holds, with lazy rows nil when unchanged from `previous`.
struct StructuredListProjection: Sendable {
    let list: Wire.StructuredList
    let rows: StructuredListState.Rows?
    let filterOffer: UInt64?

    nonisolated static func projected(
        surface: Wire.StructuredListSurface, instanceID: UInt64 = 0,
        from chrome: MingaChromeSnapshot, previous: MingaChromeSnapshot?
    ) -> StructuredListProjection? {
        guard let list = chrome.structuredList(for: surface.rawValue, instanceID: instanceID), list.offer != 0 else { return nil }
        return project(surface: surface, list: list, from: chrome, previous: previous)
    }

    nonisolated static func projectedAll(
        surface: Wire.StructuredListSurface, from chrome: MingaChromeSnapshot,
        previous: MingaChromeSnapshot?
    ) -> [StructuredListProjection] {
        let count = chrome.structuredListCount(for: surface.rawValue)
        return (0..<count).compactMap { index in
            guard let list = chrome.structuredList(for: surface.rawValue, at: index), list.offer != 0 else { return nil }
            return project(surface: surface, list: list, from: chrome, previous: previous)
        }
    }

    nonisolated private static func project(
        surface: Wire.StructuredListSurface, list: MingaStructuredList,
        from chrome: MingaChromeSnapshot, previous: MingaChromeSnapshot?
    ) -> StructuredListProjection {
        let rows = chrome.hasSameStructuredListRows(for: surface.rawValue, instanceID: list.instanceID, as: previous)
            ? nil
            : StructuredListState.Rows(SnapshotStructuredListRows(rows: chrome.structuredListLazyRows(for: surface.rawValue, instanceID: list.instanceID)))
        return StructuredListProjection(
            list: Wire.StructuredList(
                surface: surface,
                instanceID: list.instanceID,
                placement: list.placement,
                offer: list.offer,
                focused: list.focused != 0,
                flags: Wire.StructuredListFlags(rawValue: list.flags),
                status: Wire.StructuredListStatus(rawValue: list.status) ?? .ready,
                statusLabel: list.statusLabel,
                heightPercent: list.heightPercent,
                selectedID: list.selectedID,
                currentID: list.currentID,
                markedID: list.markedID,
                anchorID: list.anchorID,
                resumeGeneration: list.resumeGeneration,
                scrollSequence: list.scrollSequence,
                title: list.title,
                subtitle: list.subtitle,
                footerCaption: list.footerCaption,
                hints: list.hints.map {
                    Wire.StructuredListHint(key: $0.key, label: $0.label, actionID: $0.actionID, accessibilityLabel: $0.accessibilityLabel)
                },
                controls: list.controls.map {
                    Wire.StructuredListControl(
                        kind: Wire.StructuredListControlKind(rawValue: $0.kind) ?? .toolbar,
                        key: $0.key, label: $0.label, value: $0.value, actionID: $0.actionID,
                        accessibilityLabel: $0.accessibilityLabel,
                        tone: Wire.StructuredListTone(rawValue: $0.tone) ?? .none,
                        flags: Wire.StructuredListControlFlags(rawValue: $0.flags)
                    )
                },
                banner: list.banner.map {
                    Wire.StructuredListBanner(
                        id: $0.id, tone: Wire.StructuredListTone(rawValue: $0.tone) ?? .none,
                        message: $0.message, actionID: $0.actionID, actionLabel: $0.actionLabel
                    )
                },
                empty: list.empty.title.isEmpty ? nil : Wire.EmptyList(list.empty),
                firstRetainedID: list.firstRetainedID
            ),
            rows: rows,
            filterOffer: list.filterOffer
        )
    }
}

extension Wire.EditorNotification {
    /// The notification cards `chrome` holds, or none when a keyframe left them out.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> [Wire.EditorNotification] {
        (chrome.notifications ?? []).map(Wire.EditorNotification.init)
    }
}

/// The visible project home a chrome snapshot holds, as `EmptyStateState` takes it.
struct EmptyStateProjection: Sendable {
    let snapshot: EmptyStateSnapshot

    /// The home `chrome` holds, or nil while it is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> EmptyStateProjection? {
        chrome.emptyState.map { home in
            let sections = home.sections.map { section in
                EmptyStateSectionModel(
                    sectionId: section.sectionID,
                    title: section.title,
                    items: section.items.map { item in
                        EmptyStateItemModel(
                            kind: item.kind,
                            itemId: item.id,
                            label: item.label,
                            detail: item.detail,
                            jumpKey: item.jumpKey,
                            chord: item.chord,
                            icon: item.icon,
                            iconColor: EmptyStateState.color(from: item.iconColor),
                            meta: item.meta,
                            state: item.state,
                            iconKind: item.iconKind,
                            stateCode: item.stateCode,
                            group: item.group,
                            flags: item.flags,
                            needsYouCount: item.needsYouCount,
                            workingCount: item.workingCount,
                            branch: item.branch,
                            changedCount: item.changedCount,
                            openFilesCount: item.openFilesCount,
                            gitStatus: item.gitStatus,
                            lineHint: item.lineHint,
                            dirPath: item.dirPath,
                            filename: item.filename,
                            errorCount: item.errorCount,
                            recencyLabel: item.recencyLabel,
                            targetLabel: item.targetLabel,
                            snippet: item.snippet
                        )
                    },
                    empty: section.empty,
                    activeCount: section.activeCount
                )
            }
            return EmptyStateProjection(
                snapshot: EmptyStateSnapshot(
                    version: home.version,
                    place: home.place,
                    title: home.title,
                    path: home.path,
                    projectIcon: home.projectIcon,
                    gitBranch: home.gitBranch,
                    gitChangedCount: home.gitChangedCount,
                    lastCommitAge: home.lastCommitAge,
                    folderNote: home.folderNote,
                    needsYouCount: home.needsYouCount,
                    workingCount: home.workingCount,
                    reviewLabel: home.reviewLabel,
                    reviewShortcut: home.reviewShortcut,
                    status: home.status,
                    note: home.note,
                    focusedId: home.focusedID,
                    composerFocused: home.composerFocused,
                    composerText: home.composerText,
                    composerImageOffer: home.composerImageOffer,
                    composerImages: home.composerImages.map { HomeComposerImage(id: $0.id, name: $0.name) },
                    composerTargetLabel: home.composerTargetLabel,
                    composerIsScratch: home.composerIsScratch,
                    composerPlaceholder: home.composerPlaceholder,
                    composerFocusHint: home.composerFocusHint,
                    modelLabel: home.modelLabel,
                    thinkingLabel: home.thinkingLabel,
                    providerStatus: home.providerStatus,
                    installingLabel: home.installingLabel,
                    sections: sections
                )
            )
        }
    }
}

extension OnboardingSnapshot {
    init(_ raw: MingaOnboarding) {
        func mapLine(_ line: MingaOnboardingConfigPreviewLine) -> OnboardingConfigPreviewLine {
            OnboardingConfigPreviewLine(
                lineNumber: line.lineNumber,
                isActiveStep: line.isActiveStep,
                twistKind: line.twistKind,
                tokens: line.tokens.map { OnboardingToken(text: $0.text, tone: $0.tone) }
            )
        }

        self.init(
            stepIndex: raw.stepIndex,
            steps: raw.steps.map {
                OnboardingStep(id: $0.id, label: $0.label, subtitle: $0.subtitle, completed: $0.completed)
            },
            header: OnboardingHeader(
                headerSubtitle: raw.header.headerSubtitle,
                configPathDisplay: raw.header.configPathDisplay,
                saveError: raw.header.saveError,
                statusLabel: raw.header.statusLabel
            ),
            keys: OnboardingKeysSection(
                editingModel: raw.keys.editingModel,
                options: raw.keys.options.map { opt in
                    OnboardingEditingModelOption(
                        id: opt.id,
                        title: opt.title,
                        badge: opt.badge,
                        description: opt.description,
                        selected: opt.selected,
                        hints: opt.hints.map { OnboardingKeyHint(key: $0.key, label: $0.label, tone: $0.tone) }
                    )
                },
                previewTitle: raw.keys.previewTitle,
                previewBadge: raw.keys.previewBadge,
                previewRows: raw.keys.previewRows.map {
                    OnboardingPreviewRow(description: $0.description, key: $0.key)
                },
                paletteTitle: raw.keys.paletteTitle,
                paletteCrumb: raw.keys.paletteCrumb,
                paletteItems: raw.keys.paletteItems.map {
                    OnboardingPaletteItem(label: $0.label, key: $0.key, muted: $0.muted)
                }
            ),
            appearance: OnboardingAppearanceSection(
                theme: raw.appearance.theme,
                themeOptions: raw.appearance.themeOptions.map {
                    OnboardingThemeOption(id: $0.id, label: $0.label, description: $0.description, selected: $0.selected)
                },
                fontFamily: raw.appearance.fontFamily,
                fontOptions: raw.appearance.fontOptions.map {
                    OnboardingFontOption(name: $0.name, bundled: $0.bundled, installed: $0.installed, selected: $0.selected)
                },
                customFontSelected: raw.appearance.customFontSelected,
                customFontText: raw.appearance.customFontText,
                customFontFocused: raw.appearance.customFontFocused,
                customFontStatus: raw.appearance.customFontStatus,
                customFontStatusText: raw.appearance.customFontStatusText,
                fontSize: raw.appearance.fontSize,
                fontLigatures: raw.appearance.fontLigatures,
                fontZoomHint: raw.appearance.fontZoomHint,
                ligatureSample: raw.appearance.ligatureSample,
                sampleLines: raw.appearance.sampleLines.map(mapLine)
            ),
            configPreviewLines: raw.configPreviewLines.map(mapLine),
            nav: OnboardingNav(
                canBack: raw.nav.canBack,
                canNext: raw.nav.canNext,
                nextLabel: raw.nav.nextLabel,
                nextKey: raw.nav.nextKey,
                backLabel: raw.nav.backLabel,
                backKey: raw.nav.backKey,
                skipLabel: raw.nav.skipLabel,
                skipKey: raw.nav.skipKey,
                footerMoveKey: raw.nav.footerMoveKey,
                footerMoveLabel: raw.nav.footerMoveLabel,
                footerNextKey: raw.nav.footerNextKey,
                footerNextLabel: raw.nav.footerNextLabel
            ),
            ai: OnboardingAiSection(
                plugins: raw.ai.plugins.map { p in
                    OnboardingAiPlugin(
                        id: p.id,
                        name: p.name,
                        description: p.description,
                        cliName: p.cliName,
                        cliStatus: p.cliStatus,
                        cliStatusText: p.cliStatusText,
                        installGuidance: p.installGuidance,
                        selected: p.selected,
                        restartHint: p.restartHint
                    )
                },
                appleIntelligence: OnboardingAppleIntelligence(
                    visible: raw.ai.appleIntelligence.visible,
                    status: raw.ai.appleIntelligence.status,
                    reason: raw.ai.appleIntelligence.reason,
                    selected: raw.ai.appleIntelligence.selected,
                    canToggle: raw.ai.appleIntelligence.canToggle,
                    sourceLabel: raw.ai.appleIntelligence.sourceLabel,
                    label: raw.ai.appleIntelligence.label
                ),
                oauth: OnboardingOAuthState(
                    status: raw.ai.oauth.status,
                    error: raw.ai.oauth.error,
                    statusLabel: raw.ai.oauth.statusLabel,
                    actionLabel: raw.ai.oauth.actionLabel
                ),
                apiKeyProviders: raw.ai.apiKeyProviders.map { p in
                    OnboardingApiKeyProvider(id: p.id, label: p.label, placeholder: p.placeholder)
                },
                savedApiKeys: raw.ai.savedApiKeys.map { k in
                    OnboardingSavedApiKey(
                        providerID: k.providerID,
                        providerLabel: k.providerLabel,
                        maskedValue: k.maskedValue
                    )
                },
                gateway: OnboardingGateway(
                    expanded: raw.ai.gateway.expanded,
                    hasExisting: raw.ai.gateway.hasExisting,
                    existingGuidance: raw.ai.gateway.existingGuidance,
                    name: raw.ai.gateway.name,
                    baseURL: raw.ai.gateway.baseURL,
                    hasToken: raw.ai.gateway.hasToken,
                    verifyStatus: raw.ai.gateway.verifyStatus,
                    verifyError: raw.ai.gateway.verifyError,
                    validationError: raw.ai.gateway.validationError,
                    discoveredModels: raw.ai.gateway.discoveredModels.map { m in
                        OnboardingGatewayModel(
                            id: m.id,
                            selected: m.selected,
                            tools: m.tools,
                            contextWindow: m.contextWindow,
                            maxOutput: m.maxOutput
                        )
                    },
                    manualModels: raw.ai.gateway.manualModels.map { m in
                        OnboardingGatewayModel(
                            id: m.id,
                            selected: m.selected,
                            tools: m.tools,
                            contextWindow: m.contextWindow,
                            maxOutput: m.maxOutput
                        )
                    },
                    canVerify: raw.ai.gateway.canVerify,
                    hasDraft: raw.ai.gateway.hasDraft
                ),
                credentialsNote: raw.ai.credentialsNote,
                configPreviewFootnote: raw.ai.configPreviewFootnote
            ),
            finish: OnboardingFinishResult(
                phase: raw.finish.phase,
                applyOutcome: raw.finish.applyOutcome,
                statusText: raw.finish.statusText,
                recoveryText: raw.finish.recoveryText,
                restartSummary: raw.finish.restartSummary,
                canRetry: raw.finish.canRetry,
                canOpenHome: raw.finish.canOpenHome,
                canContinueToHome: raw.finish.canContinueToHome
            ),
            integrations: OnboardingIntegrationsSection(
                mcpMode: raw.integrations.mcpMode,
                mcpSummary: raw.integrations.mcpSummary,
                harnesses: raw.integrations.harnesses.map { h in
                    OnboardingMcpHarness(
                        id: h.id,
                        label: h.label,
                        detected: h.detected,
                        selectable: h.selectable,
                        selected: h.selected,
                        installHint: h.installHint,
                        result: h.result,
                        resultDetail: h.resultDetail
                    )
                },
                remoteHosts: raw.integrations.remoteHosts.map { r in
                    OnboardingRemoteHost(
                        id: r.id,
                        display: r.display,
                        host: r.host,
                        user: r.user,
                        hasPort: r.hasPort,
                        port: r.port
                    )
                },
                remoteDraft: raw.integrations.remoteDraft,
                canAddRemote: raw.integrations.canAddRemote,
                remoteError: raw.integrations.remoteError
            ),
            extras: OnboardingExtrasSection(
                installCli: raw.extras.installCli,
                cliAlreadyInstalled: raw.extras.cliAlreadyInstalled,
                cliStatusNote: raw.extras.cliStatusNote,
                approvalMode: raw.extras.approvalMode,
                sandboxEnabled: raw.extras.sandboxEnabled,
                sandboxAvailable: raw.extras.sandboxAvailable,
                sandboxStatusNote: raw.extras.sandboxStatusNote,
                sandboxTooltip: raw.extras.sandboxTooltip,
                extensionSource: raw.extras.extensionSource,
                extensions: raw.extras.extensions.map { e in
                    OnboardingExtensionOption(
                        id: e.id,
                        label: e.label,
                        recommended: e.recommended,
                        selected: e.selected,
                        supportsHex: e.supportsHex,
                        supportedSourcesNote: e.supportedSourcesNote
                    )
                },
                finishTasks: raw.extras.finishTasks.map { t in
                    OnboardingFinishTask(
                        id: t.id,
                        label: t.label,
                        status: t.status,
                        detail: t.detail
                    )
                }
            )
        )
    }
}

extension NewProjectModalSnapshot {
    nonisolated init(_ modal: MingaNewProjectModal) {
        self.init(
            isExistingGit: modal.isExistingGit,
            submitting: modal.submitting,
            canSubmit: modal.canSubmit,
            title: modal.title,
            pathText: modal.pathText,
            resolvedPath: modal.resolvedPath,
            error: modal.error,
            statusText: modal.statusText,
            createHint: modal.createHint,
            submitLabel: modal.submitLabel,
            submitKey: modal.submitKey,
            cancelLabel: modal.cancelLabel,
            cancelKey: modal.cancelKey,
            steps: modal.steps
        )
    }
}

extension Wire.ConfigState {
    /// The settings `chrome` holds, or nil when no frame has sent them.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> Wire.ConfigState? {
        chrome.configState.map(Wire.ConfigState.init)
    }
}

extension Wire.MenuBarItem {
    /// The menu bar `chrome` holds, or nil when no frame has sent it.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> [Wire.MenuBarItem]? {
        chrome.menuBar?.map {
            Wire.MenuBarItem(path: $0.path, label: $0.label, section: $0.section, kind: $0.kind, command: $0.command, platformKey: $0.platformKey)
        }
    }
}

extension PreparedThemeUpdate {
    /// The theme slots `chrome` holds, or nil when no frame has sent a theme.
    nonisolated static func projectedSlots(from chrome: MingaChromeSnapshot) -> [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)]? {
        chrome.theme?.map(\.components)
    }
}

private extension GutterThemeColors {
    /// The gutter colours `theme` names.
    @MainActor
    init(theme tc: ThemeColors) {
        self.init(
            fg: tc.gutterFgRGB, currentFg: tc.gutterCurrentFgRGB, errorFg: tc.gutterErrorFgRGB,
            warningFg: tc.gutterWarningFgRGB, infoFg: tc.gutterInfoFgRGB, hintFg: tc.gutterHintFgRGB,
            foldFg: tc.gutterFoldFgRGB, gitAddedFg: tc.gitAddedFgRGB, gitModifiedFg: tc.gitModifiedFgRGB,
            gitDeletedFg: tc.gitDeletedFgRGB
        )
    }
}

private extension Wire.EditorNotification {
    /// The card the core committed; `UInt32.max` auto-dismiss is a card that stays.
    init(_ card: MingaNotificationCard) {
        self.init(
            id: card.id, level: NotificationLevel(rawValue: card.level), flags: card.flags,
            createdAt: card.createdAt, updatedAt: card.updatedAt,
            autoDismissMs: card.autoDismissMs == UInt32.max ? nil : card.autoDismissMs,
            title: card.title, body: card.body, source: card.source,
            actions: card.actions.map { Wire.NotificationAction(id: $0.id, label: $0.label, key: $0.key) },
            repeatCount: card.repeatCount
        )
    }
}

private extension Wire.EmptyStateSection {
    init(_ section: MingaEmptyStateSection) {
        self.init(
            sectionId: section.sectionID, title: section.title,
            items: section.items.map {
                Wire.EmptyStateItem(
                    kind: $0.kind, id: $0.id, label: $0.label, detail: $0.detail, jumpKey: $0.jumpKey, chord: $0.chord,
                    icon: $0.icon, iconColorRGB: $0.iconColor, meta: $0.meta, state: $0.state
                )
            },
            empty: section.empty
        )
    }
}

private extension Wire.ConfigState {
    /// The settings the core committed. A name sent twice keeps its last value.
    init(_ config: MingaConfigState) {
        var options: [String: SettingValue] = [:]
        for option in config.options {
            switch option.value {
            case .bool(let value): options[option.name] = .bool(value)
            case .int(let value): options[option.name] = .int(Int(value))
            case .string(let value): options[option.name] = .string(value)
            case .atom(let value): options[option.name] = .atom(value)
            case .float(let value): options[option.name] = .float(value)
            }
        }
        self.init(
            options: options,
            themePreviews: config.themePreviews.map {
                Wire.ThemePreview(name: $0.name, atom: $0.atom, editorBg: $0.editorBg, editorFg: $0.editorFg, accent: $0.accent)
            },
            keybindings: config.keybindings.map {
                Wire.KeybindingEntry(mode: $0.mode, key: $0.key, command: $0.command, description: $0.description)
            }
        )
    }
}

// MARK: - Extension chrome from the core

extension Wire.ExtensionOverlayEntry {
    /// The extension overlay entries `chrome` holds, or none when no frame sent them.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> [Wire.ExtensionOverlayEntry] {
        (chrome.extensionOverlay ?? []).map(Wire.ExtensionOverlayEntry.init)
    }
}

private extension Wire.ExtensionOverlayEntry {
    init(_ entry: MingaExtensionOverlayEntry) {
        self.init(
            extensionName: entry.extensionName, overlayID: entry.overlayID, windowID: entry.windowID,
            row: entry.row, col: entry.col, shape: entry.shape,
            colorR: UInt8((entry.fg >> 16) & 0xFF), colorG: UInt8((entry.fg >> 8) & 0xFF), colorB: UInt8(entry.fg & 0xFF),
            opacity: entry.opacity, content: entry.content
        )
    }
}

private extension Wire.PromptCompletion {
    init(_ completion: MingaAgentChatCompletion) {
        self.init(
            type: completion.kind, selected: completion.selected, anchorLine: completion.anchorLine,
            anchorCol: completion.anchorCol,
            candidates: completion.candidates.map {
                Candidate(name: $0.name, detail: $0.detail, id: $0.id, tag: $0.tag, group: $0.group, matches: $0.matches)
            },
            note: completion.note
        )
    }
}

private extension AgentQuestionOffer {
    init(_ card: MingaAgentQuestion) {
        self.init(
            offer: card.offer, focused: card.focused, step: card.step,
            steps: card.steps.map { Step(header: $0.header, answered: $0.answered) },
            prompt: card.prompt, multiSelect: card.multiSelect,
            options: card.options.map {
                Option(label: $0.label, description: $0.description, recommended: $0.recommended, checked: $0.checked)
            },
            highlight: card.highlight, typed: card.typed, editing: card.editing, cursor: card.cursor,
            submitLabel: card.submitLabel, queueNote: card.queueNote
        )
    }
}

private extension AgentStopTarget {
    init(_ target: MingaAgentTurnTarget, keyHint: String? = nil) {
        self.init(sessionID: target.sessionID, requestID: target.requestID, keyHint: keyHint)
    }
}

private extension AgentChatLifecycle {
    /// The lifecycle the core committed. A kind or remedy a newer core adds reads as a live conversation or no remedy, never a crash.
    init(_ lifecycle: MingaAgentChatLifecycle?) {
        guard let lifecycle else { self = .conversation; return }
        let notice = AgentLifecycleNotice(headline: lifecycle.headline, note: lifecycle.note)
        switch lifecycle.kind {
        case 1:
            self = .starting(notice: notice)
        case 2:
            let remedy = AgentStartRemedy.Kind(rawValue: lifecycle.remedy).map {
                AgentStartRemedy(kind: $0, label: lifecycle.actionLabel, keyHint: lifecycle.keyHint)
            }
            self = .failed(reason: lifecycle.reason, remedy: remedy, notice: notice)
        case 3:
            self = .unavailable(notice: notice)
        case 4:
            self = .disconnected(reason: lifecycle.reason, label: lifecycle.actionLabel, key: lifecycle.keyHint, notice: notice)
        default:
            self = .conversation
        }
    }
}

private extension AgentPaneLabel {
    /// The core's pane label byte: 1 unfocused, 2 focused, anything else no label.
    init(wire: UInt8) {
        switch wire {
        case 1: self = .unfocused
        case 2: self = .focused
        default: self = .none
        }
    }
}
