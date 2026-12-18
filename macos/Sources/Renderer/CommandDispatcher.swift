/// Routes decoded protocol commands to FrameState and GUIState, triggering rendering.
///
/// Rendering is semantic-first: content flows through gui_window_content (0x80)
/// and the dedicated gui_* opcodes. The cell-paradigm commands (draw_text,
/// set_cursor, clear, region tracking) were retired in protocol_version 2.
///
/// ## Frame transactions (#2747)
///
/// Every BEAM frame is bracketed by `begin_frame` and `commit_frame`. Between
/// the two, commands compile into typed domain updates in a value-semantic
/// `PreparedFrameTransactionBuilder`; presented state remains untouched.
/// Window deltas and resource references resolve while staging. At commit the
/// builder freezes, and its content-only verdict goes to the `FrameCommitAuthority`
/// (the shared Rust core, `EditorCoreSession`), which alone decides whether the
/// frame commits, checks its identity, and answers the BEAM. The frozen
/// transaction publishes in one focused GUI publication boundary only when the
/// core applied the frame, so an invalid frame cannot partially publish.
///
/// A rejection from the core discards the transaction and, when the core asks
/// for recovery, raises a subtle resync-pending hint (`GUIState.resyncState`)
/// until a keyframe commits. Shell effects (title, window background,
/// clipboard, fonts, protocol errors, quit responses, desktop notifications)
/// come only from the core's effect queue, drained once after each settlement.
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
    /// How many tasks need you changed; the app shows it on the Dock badge while it is in the background.
    case needsYouCountChanged(Int)
}

private enum CommitEffect {
    case application(ApplicationCommitEffect)
    case warningLog(String)
}

/// Dispatches render commands to FrameState (metadata) and GUIState (chrome).
@MainActor
package final class CommandDispatcher {
    package typealias ApplicationEffectSink = @MainActor (ApplicationCommitEffect) -> Void

    /// Per-frame metadata for the Metal render pass.
    package var frameState: FrameState

    /// Font manager for per-span font family support.
    package var fontManager: FontManager?

    /// Called after each `commit_frame` command promotes its staged transaction.
    /// The renderer hooks into this to trigger a GPU frame.
    package var onFrameReady: (() -> Void)?

    /// Called after each `commit_frame` command so recovery logic knows the
    /// BEAM is still responding to input (formerly `onBatchEnd`, renamed for the
    /// frame-transaction model in #2219 child D).
    package var onFramePresented: (() -> Void)?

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
    private let resourcePolicy: FrameResourcePolicy
    private let applicationEffectSink: ApplicationEffectSink

    /// Local identity of the BEAM connection whose decoded work may mutate this dispatcher.
    package private(set) var connectionID: UInt64 = 0

    /// Records input-to-apply and input-to-presentation as separate milestones.
    /// A committed transaction marks apply only; Metal owns submission/completion.
    package let latency = LatencyRecorder()

    /// Correlates exact presentation postconditions without depending on telemetry.
    package let operationReadiness = OperationReadinessTracker()

    /// Input sequence attached to the newest applied frame awaiting a draw.
    private var pendingPresentationInputSeq: UInt32 = 0

    /// The newest complete committed editor snapshot available for Metal submission.
    package private(set) var committedEditorSnapshot: CommittedEditorSnapshot?
    /// The core chrome the last published frame left. Focus and search are applied when a newer snapshot carries a command this one does not share, which is when a frame sent it.
    private var committedChrome: MingaChromeSnapshot?
    /// The core conversation the last published frame left, taken with `committedChrome`. The chat is applied when a newer snapshot holds a chat this one does not share, which is when a frame sent `gui_agent_chat`; this snapshot stays alive until then, so the comparison holds.
    private var committedConversation: MingaConversationSnapshot?
    /// Publishes the main transcript of each committed conversation onto the agent chat, building entries only for the messages a frame added.
    package let mainTranscript = CoreTranscriptPublisher(.main)
    /// Publishes the open subagent peek's child transcript onto the peek's chat state.
    package let peekTranscript = CoreTranscriptPublisher(.peek)
    /// The task review document built from `committedChrome`'s open review. Its node index is rebuilt only when a frame sends new nodes.
    private var committedTaskReview: Wire.TaskReviewDocument?


    /// Whether the last committed editor draws gutter margins beside every pane's text, an input to the
    /// text inset the frontend reports (ADR-0001, #5436). Like `frameState.lineSpacing`, it survives a BEAM
    /// reconnect, so `ready` reports what an unchanged resize reports. The replacement BEAM's first committed frame replaces it.
    package private(set) var drawsGutterMargins = false

    /// The exact editor presentation associated with the last successful Metal presentation.
    package private(set) var visibleEditorPresentation: VisibleEditorPresentation?
    package let textPresentationLeases = TextPresentationLeases()

    private struct ScrollEditRecord: Sendable {
        let fromBufferSequence: UInt64
        let toBufferSequence: UInt64
        let shifts: [GUISourceLineShift]
        let newLastTextLine: UInt32
        let shiftsKnown: Bool
    }

    private var scrollEditHistory: [UInt16: [ScrollEditRecord]] = [:]
    private static let maxScrollEditHistory = 128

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
        guard let records = scrollEditHistory[windowId],
              let startIndex = records.firstIndex(where: { $0.fromBufferSequence == fromBufferSequence }),
              records.last?.toBufferSequence == toBufferSequence else {
            return min(line, maxTextLine)
        }
        var currentLine = line
        var expectedFrom = fromBufferSequence
        for record in records[startIndex...] {
            guard record.fromBufferSequence == expectedFrom, record.shiftsKnown else {
                return min(line, maxTextLine)
            }
            for shift in record.shifts {
                currentLine = shift.shiftedLine(
                    currentLine,
                    newLastTextLine: shift.newLastTextLine ?? record.newLastTextLine
                )
            }
            expectedFrom = record.toBufferSequence
        }
        guard expectedFrom == toBufferSequence else {
            return min(line, maxTextLine)
        }
        return currentLine
    }

    private func recordScrollTransition(windowId: UInt16, previous: GUIWindowContent?, next: GUIWindowContent, reset: Bool) {
        if reset {
            scrollEditHistory.removeValue(forKey: windowId)
            return
        }
        guard let prevSeq = previous?.scrollPresentation?.bufferSequence,
              let nextSeq = next.scrollPresentation?.bufferSequence,
              nextSeq != prevSeq else { return }
        if nextSeq < prevSeq {
            scrollEditHistory.removeValue(forKey: windowId)
            return
        }
        let record = ScrollEditRecord(
            fromBufferSequence: prevSeq,
            toBufferSequence: nextSeq,
            shifts: next.sourceLineShifts,
            newLastTextLine: next.lastTextSourceLine,
            shiftsKnown: next.rowStore.mode.isResident && next.rowsUpdate == .splices
        )
        var list = scrollEditHistory[windowId, default: []]
        if let last = list.last, last.toBufferSequence != prevSeq {
            list.removeAll(keepingCapacity: true)
        }
        list.append(record)
        if list.count > Self.maxScrollEditHistory {
            list.removeFirst(list.count - Self.maxScrollEditHistory)
        }
        scrollEditHistory[windowId] = list
    }

    /// Backward-compatible view of the visible semantic snapshot.
    package var visibleEditorSnapshot: CommittedEditorSnapshot? { visibleEditorPresentation?.snapshot }

    /// The committed editor frame identity awaiting Metal presentation, owned by the editor lifecycle rather than telemetry.
    private var pendingEditorPresentationFrame: GUICommittedFrame?
    private var openPresentationTarget: PresentationTarget?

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

    // MARK: - Frame transaction staging (#2219 child D)

    /// frame_seq of the currently open `begin_frame`, or nil when no transaction
    /// is open. Set on `begin_frame`, cleared on `commit_frame` or invalidation.
    package private(set) var openFrameSeq: UInt32?

    /// base_frame_seq and BEAM-owned generation of the open transaction.
    private var openBaseFrameSeq: UInt32 = 0
    private var openGeneration: UInt32 = 0
    /// Swift's verdict on a frame its decoder broke, until the core settles that frame or the next begin_frame.
    private var swiftFailureReason: UInt8?

    /// Value-semantic builder for the open frame. Commands are classified and
    /// window deltas are resolved during staging; commit only freezes and publishes.
    private var transactionBuilder: PreparedFrameTransactionBuilder?

    /// The open `FrameStage` signpost interval. One interval covers the builder seed and every staged command of a frame within one packet; it closes at commit, rejection, or the end of the packet, so it never includes time spent waiting for the next packet.
    private var openStageInterval: OSSignpostIntervalState?

    /// Font resources known to the publisher. Font id 0 is the primary font.
    private var registeredFontIds: Set<UInt8> = [0]

    /// Reports how the core settled each frame, after Swift published or rejected it. The core has already queued the status; this only observes it.
    package var onTransactionResult: ((FrameTransactionResult) -> Void)?

    /// Decides every frame's commit and status. `EditorCoreSession` (the shared Rust core) on a live connection; previews and tests of hand-built commands use `LocalPreviewFrameAuthority`. The initializer has no default, so a call site cannot bypass the core by forgetting to choose.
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
    /// Swift's content verdict on the last frame it froze, with its detail (nil when the frame passed). The core's status carries only the reason byte; this keeps the detail for logs and tests.
    package private(set) var lastStagingRefusal: PreparedFrameRejection?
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
        resourcePolicy: FrameResourcePolicy = .default,
        frameAuthority: FrameCommitAuthority,
        applicationEffectSink: @escaping ApplicationEffectSink
    ) {
        self.frameAuthority = frameAuthority
        self.frameState = FrameState(cols: cols, rows: rows)
        self.guiState = guiState
        self.resourcePolicy = resourcePolicy
        self.applicationEffectSink = applicationEffectSink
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
        textPresentationLeases.replaceConnection()
        committedEditorSnapshot = nil
        committedChrome = nil
        committedConversation = nil
        mainTranscript.replaceConnection()
        peekTranscript.replaceConnection()
        committedTaskReview = nil
        visibleEditorPresentation = nil
        guiState.actMenuState.updatePresentedCaret(nil)
        guiState.actMenuState.keyboardPresentation.reset()
        guiState.actMenuState.requestPresentation.reset()
        pendingEditorPresentationFrame = nil
        openPresentationTarget = nil
        operationReadiness.replaceConnection()

        openFrameSeq = nil
        openBaseFrameSeq = 0
        openGeneration = 0
        endStageInterval()
        transactionBuilder = nil
        registeredFontIds = [0]
        lastPublicationOperationCounts = nil
        lastCommittedInputSeq = 0
        swiftFailureReason = nil
        lastStagingRefusal = nil
        frameAuthority.replaceConnection()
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

    /// Entry point from the protocol reader: one packet, as the core's deliveries and Swift's decode. Swift stages the decoded commands; at each `commit_frame` the core settles the frame with Swift's verdict, and at the end of the packet it settles whatever is left in wire order. All of it happens in this one call, before the reader may read the next packet.
    package func dispatch(_ packet: InboundPacket) {
        let connection = deliveryEpoch
        frameAuthority.receive(packet.deliveries)
        switch packet.decoded {
        case .frame(let frame):
            dispatch(frame)
            // A callback retired or replaced the connection mid-packet; the rest of the packet belongs to the old one.
            guard deliveryEpoch == connection else { return }
            finishPacket()
        case .failure(let failure):
            finishPacket(swiftFailure: failure)
        }
    }

    /// Dispatches one queued packet only when its handoff belongs to the live connection.
    package func dispatch(_ packet: InboundPacket, connectionID: UInt64) {
        guard isCurrentConnection(connectionID), !connectionRetired else { return }
        dispatch(packet)
    }

    /// Stages every immutable command from one decoded packet through the same
    /// prepared-transaction builder. Packet decoding itself remains off-main.
    /// The core's deliveries for the packet must already be received, and
    /// `finishPacket` settles what the commands left.
    package func dispatch(_ frame: DecodedFrame) {
        let connection = deliveryEpoch
        for decoded in frame.commands {
            guard deliveryEpoch == connection else { break }
            dispatch(
                decoded.command, opcode: decoded.opcode,
                resourceWeight: decoded.resourceWeight
            )
        }
        endStageInterval()
    }

    /// Settles every delivery of the packet that Swift's commands did not reach: out-of-band commands, failed transactions, and any frame Swift could not stage. When Swift's decoder failed, its open transaction is discarded and the failure is its verdict on every frame left.
    package func finishPacket(swiftFailure: DecodedFrameFailure? = nil) {
        if let swiftFailure {
            PortLogger.error("Protocol decode error: \(swiftFailure.error)")
            discardOpenTransaction()
            // The failure is Swift's verdict on the frame it broke, even when that frame's commit arrives in a later packet; the next begin_frame forgets it.
            swiftFailureReason = swiftFailure.error.isResourceFailure
                ? GeneratedProtocol.FrameRejectionReason.resourcePolicy.rawValue
                : GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue
        }
        settle(.unstaged(reason: swiftFailureReason ?? GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue), staged: nil)
    }

    package func dispatch(_ command: RenderCommand, opcode: UInt8? = nil) {
        let measured = (try? FrameResourceWeight.measuringOwnedPayload(command))
            ?? FrameResourceWeight()
        let resourceWeight = (try? measured.adding(FrameResourceWeight(commands: 1)))
            ?? FrameResourceWeight(commands: 1)
        dispatch(command, opcode: opcode, resourceWeight: resourceWeight)
    }

    private func dispatch(
        _ command: RenderCommand, opcode: UInt8?,
        resourceWeight: FrameResourceWeight
    ) {
        if command.isCoreShellEffect {
            // The core's effect queue is the only source of shell effects; the decoder never stages these.
            return
        }
        switch command {
        case .beginFrame(let frameSeq, let baseFrameSeq, let generation):
            beginTransaction(frameSeq: frameSeq, baseFrameSeq: baseFrameSeq, generation: generation)

        case .commitFrame(let frameSeq, let seq):
            commitTransaction(frameSeq: frameSeq, inputSeq: seq)

        // Out-of-band commands the core has no effect for: Swift acts on its own
        // decoded copy. Inside an open transaction they stage for atomic
        // publication; outside one they apply at once. None is ever answered with
        // a status.
        case .setLinkCursor, .registerFont:
            if openFrameSeq != nil {
                stageInOpenTransaction(command, resourceWeight: resourceWeight)
            } else {
                applyLocal(command)
            }

        case .resetProbe:
            // The core abandons an open transaction at a reset probe, so Swift drops its builder too: the frame's commit is no longer a frame either side can settle.
            discardOpenTransaction()
            applyLocal(command)

        case .guiFileLocationAction, .guiDropResult:
            applyLocal(command)

        case .guiRequest(let request):
            onFileDialogRequest?(request)

        case .presentationOperation(let operation):
            let focusReady = requestPresentationFocus?() ?? false
            operationReadiness.register(operation, currentFocusReady: focusReady)

        case .presentationTarget(let target):
            if openFrameSeq != nil {
                openPresentationTarget = target
                stageInOpenTransaction(command, resourceWeight: resourceWeight)
            } else {
                PortLogger.warn("presentation_target outside a transaction was ignored")
            }

        default:
            if openFrameSeq != nil {
                // Inside a transaction: compile into typed domain updates.
                stageInOpenTransaction(command, resourceWeight: resourceWeight)
            } else if swiftFailureReason == nil {
                // The core sends no status for commands outside a transaction, so
                // Swift drops them too; the next frame carries the state. Commands
                // after a broken frame are dropped quietly up to the next begin_frame.
                let opcodeContext = opcode.map { String(format: " (opcode 0x%02X)", $0) } ?? ""
                PortLogger.warn("Out-of-transaction command\(opcodeContext) was ignored")
            }
        }
    }

    /// Compiles one command into the open transaction inside the frame's `FrameStage` interval.
    private func stageInOpenTransaction(_ command: RenderCommand, resourceWeight: FrameResourceWeight) {
        beginStageInterval(frameSeq: openFrameSeq ?? 0)
        transactionBuilder?.stage(command, resourceWeight: resourceWeight)
    }

    /// Opens the `FrameStage` interval unless this frame's staging interval is already open.
    private func beginStageInterval(frameSeq: UInt32) {
        guard openStageInterval == nil else { return }
        openStageInterval = frameTransactionSignposter.beginInterval(
            "FrameStage", id: .exclusive, "frame=\(frameSeq, privacy: .public)"
        )
    }

    /// Closes the open `FrameStage` interval, if any.
    private func endStageInterval() {
        guard let interval = openStageInterval else { return }
        frameTransactionSignposter.endInterval("FrameStage", interval)
        openStageInterval = nil
    }

    /// Opens a frame transaction. A second `begin_frame` before its matching
    /// `commit_frame` truncates the open one: Swift discards what it staged, and
    /// the core answers the truncated frame when it settles the packet.
    private func beginTransaction(frameSeq: UInt32, baseFrameSeq: UInt32, generation: UInt32) {
#if MINGA_VISIBLE_RESPONSE
        VisibleTrace.record(.begin(generation: generation, frame: frameSeq))
#endif
        if openFrameSeq != nil {
            discardOpenTransaction()
        }
        swiftFailureReason = nil
        openFrameSeq = frameSeq
        openBaseFrameSeq = baseFrameSeq
        openGeneration = generation
        openPresentationTarget = nil
        // Seed the builder from the prior committed editor snapshot — the single
        // semantic authority — never from the resident-window backing or mutable
        // FrameState mirrors (#2999 AC6). Base-0 keyframes start empty regardless.
        beginStageInterval(frameSeq: frameSeq)
        let priorSnapshot = committedEditorSnapshot
        transactionBuilder = PreparedFrameTransactionBuilder(
            frameSeq: frameSeq,
            baseFrameSeq: baseFrameSeq,
            generation: generation,
            committedWindows: priorSnapshot?.windowContents ?? [:],
            committedResidentSemantics: priorSnapshot?.windowResidentSemantics ?? [:],
            committedGutters: priorSnapshot?.windowGutters ?? [:],
            committedIndentGuides: priorSnapshot?.windowIndentGuides ?? [:],
            committedMetadata: priorSnapshot?.metadata ?? .empty,
            registeredFontIds: registeredFontIds,
            stagingLimit: resourcePolicy.staging.weight,
            residentLimit: resourcePolicy.resident.weightPerWindow
        )
    }

    /// Drops the open transaction without publishing anything. The core decides and answers the frame.
    private func discardOpenTransaction() {
        endStageInterval()
        if openFrameSeq != nil {
            operationReadiness.reject(target: openPresentationTarget)
        }
        openFrameSeq = nil
        openBaseFrameSeq = 0
        transactionBuilder = nil
        openPresentationTarget = nil
    }

    /// Freezes the open transaction into Swift's content verdict and has the core settle the frame with it. The frozen transaction publishes only when the core applied the frame. A `commit_frame` with no open transaction is the core's to ignore.
    private func commitTransaction(frameSeq: UInt32, inputSeq: UInt32) {
        endStageInterval()
        guard let open = openFrameSeq, let transactionBuilder else {
            if swiftFailureReason == nil {
                PortLogger.warn("commit_frame \(frameSeq) with no open transaction was ignored")
            }
            return
        }
        let staged = StagedFrameIdentity(generation: openGeneration, frameSeq: open, baseFrameSeq: openBaseFrameSeq)
        let target = openPresentationTarget
        openFrameSeq = nil
        self.transactionBuilder = nil
        openPresentationTarget = nil

        let freezeInterval = frameTransactionSignposter.beginInterval("FrameFreeze", id: .exclusive, "frame=\(open, privacy: .public)")
        let frozen = transactionBuilder.freeze(frameState: frameState, themeColors: guiState.themeColors)
        frameTransactionSignposter.endInterval("FrameFreeze", freezeInterval)
        let pending: PendingFrame
        switch frozen {
        case .success(let transaction):
            pending = PendingFrame(staged: staged, inputSeq: inputSeq, target: target, transaction: transaction, refusal: nil)
        case .failure(let rejection):
            pending = PendingFrame(staged: staged, inputSeq: inputSeq, target: target, transaction: nil, refusal: rejection)
        }
        lastStagingRefusal = pending.refusal
        settle(.staged(generation: staged.generation, frameSeq: open, refusal: pending.refusal?.wireCode), staged: pending)
    }

    /// A frame Swift staged, waiting for the core to settle it.
    private struct PendingFrame {
        let staged: StagedFrameIdentity
        let inputSeq: UInt32
        let target: PresentationTarget?
        var transaction: PreparedFrameTransaction?
        let refusal: PreparedFrameRejection?
    }

    /// Settles the core's waiting deliveries in wire order until it settles `pending` (or, for an unstaged input, until none is left). After each settlement Swift publishes or rejects, the core's statuses are written, and the effects it queued run once.
    private func settle(_ input: MingaSwiftFrameInput, staged staging: PendingFrame?) {
        var pending = staging
        // An effect or callback can run a nested run loop (a modal alert) that retires or replaces the connection. Everything after that belongs to the old connection and must not run or be answered.
        let connection = deliveryEpoch
        while true {
            switch frameAuthority.step(input, staged: pending?.staged) {
            case .exhausted, .unmatched:
                if let pending {
                    PortLogger.error("The core had no frame for staged frame \(pending.staged.frameSeq); it was discarded")
                    operationReadiness.reject(target: pending.target)
                }
                return
            case .outOfBand:
                let effects = frameAuthority.takeEffects()
                // A background set before the frame in wire order is the background the frame draws on, even though Swift froze the frame before the core settled the commands ahead of it.
                if let rgb = effects.lastWindowBackground, let transaction = pending?.transaction {
                    pending?.transaction = transaction.withDefaultBackground(rgb)
                }
                for effect in effects {
                    apply(effect)
                    guard deliveryEpoch == connection else { return }
                }
            case .settled(let settlement):
                let mine = settlement.paired ? pending : nil
                if mine == nil {
                    swiftFailureReason = nil
                    // The core decided the frame Swift still has open without it (its own decoder failed there), so Swift's builder can never be settled: retire it, and its commit becomes a stray the core ignores.
                    if openFrameSeq == settlement.frameSeq, openGeneration == settlement.generation {
                        discardOpenTransaction()
                    }
                }
                // The frame's own effects, queued as the core committed it.
                let effects = frameAuthority.takeEffects()
                if settlement.status == .applied, let mine, var transaction = mine.transaction {
                    // A background committed with the frame is part of what the frame draws.
                    if let rgb = effects.lastWindowBackground {
                        frameState.defaultBg = rgb
                        transaction = transaction.withDefaultBackground(rgb)
                    }
                    // The chrome the core committed with the frame: gutter authorship it draws, and the focus owner and search state it publishes.
                    let chrome = frameAuthority.chromeSnapshot()
                    // The conversation the core committed with the same frame, taken at the same settlement so the chat and the chrome never come from different frames.
                    let conversation = frameAuthority.conversationSnapshot()
                    // A theme the frame sent, which the core checked and committed, repaints everything.
                    if let chrome, !chrome.hasSameTheme(as: committedChrome), let slots = PreparedThemeUpdate.projectedSlots(from: chrome) {
                        transaction = transaction.withTheme(slots)
                    }
                    transaction = transaction.withChrome(chrome, review: taskReviewDocument(from: chrome))
                    publishApplied(
                        transaction, chrome: chrome, conversation: conversation, settlement: settlement, inputSeq: mine.inputSeq,
                        deliversExtensionRuntime: effects.contains(where: \.isExtensionRuntime)
                    )
                } else {
                    settled(settlement, frame: mine)
                }
                guard deliveryEpoch == connection else { return }
                for effect in effects {
                    apply(effect)
                    guard deliveryEpoch == connection else { return }
                }
                // The status leaves the session only now, after Swift published or rejected the frame and its effects ran, so the BEAM never advances its base past a frame Swift has not published.
                frameAuthority.acknowledge()
                if mine != nil { return }
            }
        }
    }

    /// Publishes the frozen transaction of a frame the core applied.
    private func publishApplied(
        _ transaction: PreparedFrameTransaction, chrome: MingaChromeSnapshot?, conversation: MingaConversationSnapshot?,
        settlement: MingaFrameSettlement, inputSeq: UInt32,
        deliversExtensionRuntime: Bool
    ) {
        let frameSeq = settlement.frameSeq
        let clearsResync = settlement.baseFrameSeq == 0 && resyncRecoveryState == .awaitingKeyframe
        if clearsResync { resyncRecoveryState = .clean }
        lastCommittedInputSeq = inputSeq
        let publishInterval = frameTransactionSignposter.beginInterval("FramePublish", id: .exclusive, "frame=\(frameSeq, privacy: .public)")
        publish(
            transaction, chrome: chrome, conversation: conversation, clearsResync: clearsResync,
            deliversExtensionRuntime: deliversExtensionRuntime
        )
        guiState.pickerState.acknowledgeNavigation(inputSequence: inputSeq)
        frameTransactionSignposter.endInterval("FramePublish", publishInterval)

        os_signpost(.event, log: renderLog, name: "SemanticApply", "frame=%{public}u input=%{public}u", frameSeq, inputSeq)
#if MINGA_VISIBLE_RESPONSE
        VisibleTrace.record(.apply(generation: settlement.generation, frame: frameSeq, input: inputSeq,
                                   mode: guiState.statusBarState.modeName, drawer: guiState.whichKeyState.visible))
#endif
        if pendingPresentationInputSeq != 0, pendingPresentationInputSeq != inputSeq {
            latency.discard(seq: pendingPresentationInputSeq, reason: .superseded)
        }
        latency.markApplied(seq: inputSeq)
        pendingPresentationInputSeq = inputSeq
        onTransactionResult?(.applied(generation: settlement.generation, frameSeq: frameSeq))
        if let firstRender = onFirstRender {
            firstRender()
            onFirstRender = nil
        }
        onFramePresented?()
        onFrameReady?()
    }

    /// The sole committed-GUI publication boundary. `deliversExtensionRuntime` says the frame's effects, which run right after it, hand messages to extension runtimes; the window overlay those runtimes draw in counts as changed by the frame.
    private func publish(
        _ transaction: PreparedFrameTransaction, chrome: MingaChromeSnapshot?, conversation: MingaConversationSnapshot?,
        clearsResync: Bool, deliversExtensionRuntime: Bool = false
    ) {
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
        if let resources = transaction.resources {
            for command in resources.commands { apply(command, effects: &effects) }
        }
        // Install the committed editor snapshot — the sole editor authority — before
        // any derived projection. Editor window content/gutter/geometry/cursor/
        // split/active-window state is never mirrored back into FrameState; the
        // snapshot's own frameState carries only chrome/theme render metadata.
        // A frame that changed none of the panes but a core-owned surface drawn in the editor publishes the committed panes again with the current grid, as a Swift-decoded editor command did, so the task review's nodes appear with their window's content in this frame and a placement fits the grid it was sent for.
        var editorSnapshot = transaction.editorSnapshot
        if editorSnapshot == nil, let chrome, changesCoreEditorSurface(chrome), let priorSnapshot {
            editorSnapshot = priorSnapshot
                .republished(generation: transaction.generation, frameSeq: transaction.frameSeq, frameState: frameState)
                .withChrome(chrome, review: committedTaskReview)
            finalImpact.formUnion(.editor)
        }
        if transaction.theme != nil {
            editorSnapshot = editorSnapshot?.withTheme(guiState.themeColors, gutterColors: frameState.gutterColors)
        }
        if let snapshot = editorSnapshot {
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
            if let changedWindowIds = transaction.residentProjectionWindowIds {
                projectResidentWindows(
                    from: snapshot,
                    priorSnapshot: priorSnapshot,
                    changedWindowIds: changedWindowIds,
                    effects: &effects
                )
            }
        }
        if let metadata = transaction.metadata {
            for command in metadata.commands { apply(command, effects: &effects) }
        }
        if let chrome, !chrome.hasSameStatusBar(as: committedChrome) {
            apply(StatusBarUpdate(chrome.statusBar), effects: &effects)
            finalImpact.formUnion(.shell)
        }
        if let conversation {
            if mainTranscript.publish(conversation, to: guiState.agentChatState) { finalImpact.formUnion([.shell, .editor]) }
            if peekTranscript.publish(conversation, to: guiState.subagentPeekState.transcript) { finalImpact.formUnion(.shell) }
        }
        if let chrome, !chrome.hasSameSubagentPeek(as: committedChrome) {
            guiState.subagentPeekState.publish(metadata: Wire.SubagentPeek.projected(from: chrome))
            finalImpact.formUnion(.shell)
        }
        // The chat applies after the transcript it may hide, as the staged chat command did.
        if let conversation { applyAgentChat(from: conversation, chrome: chrome, impact: &finalImpact, effects: &effects) }
        if let overlays = transaction.overlays {
            for command in overlays.commands { apply(command, effects: &effects) }
        }
        if let chrome { applyKeyboardOverlays(from: chrome, impact: &finalImpact) }
        if let chrome { applyAgentSurfaces(from: chrome, impact: &finalImpact) }
        if let chrome { applyEditorPopups(from: chrome, impact: &finalImpact) }
        if let chrome { applySidebarSurfaces(from: chrome, impact: &finalImpact, effects: &effects) }
        if let chrome { applyListDrawers(from: chrome, impact: &finalImpact) }
        if let chrome { applyShellChrome(from: chrome, impact: &finalImpact) }
        if let chrome { applyExtensionChrome(from: chrome, impact: &finalImpact) }
        if let chrome, !chrome.hasSameSearchState(as: committedChrome), let search = chrome.searchState {
            guiState.searchState.update(
                active: search.active, matchCount: search.matchCount, currentIndex: search.currentIndex,
                flags: search.flags, query: search.queryText, sessionID: search.sessionID,
                acknowledgedEditSeq: search.acknowledgedEditSeq, status: search.status
            )
            finalImpact.formUnion(.shell)
        }
        if let focus = transaction.focus {
            for command in focus.commands { apply(command, effects: &effects) }
        }
        if let chrome, !chrome.hasSameFocusOwner(as: committedChrome), let owner = chrome.focusOwner {
            // The policy owns the observable mirror as well as the native effect.
            // Delivery occurs only after this frame has passed atomic validation.
            effects.append(.application(.focusOwnerChanged(Wire.FocusOwner(
                responder: owner.responder, surface: owner.surface, windowID: owner.windowID, generation: owner.generation
            ))))
        }
        if let chrome { committedChrome = chrome }
        if let conversation { committedConversation = conversation }
        if clearsResync { guiState.resyncState.clear() }
        appendDocumentEditedEffect(effects: &effects)
        replay(effects)
        refreshConversationPaneGeometry()
        guiState.presentationMetrics.beginCommitted(frame: committed, impact: finalImpact)
        publicationCount += 1
        lastPublicationOperationCounts = transaction.operationCounts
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

    private func applyLocal(_ command: RenderCommand) {
        applyImmediately(command)
    }

    private func applyImmediately(_ command: RenderCommand) {
        var effects: [CommitEffect] = []
        apply(command, effects: &effects)
        appendDocumentEditedEffect(effects: &effects)
        replay(effects)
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
    /// from the snapshot are pruned, preserving keyframe prune behavior. Scroll
    /// presentation resets are detected against the prior committed snapshot so
    /// frontend-local scroll ownership is preserved.
    private func projectResidentWindows(
        from snapshot: CommittedEditorSnapshot,
        priorSnapshot: CommittedEditorSnapshot?,
        changedWindowIds: Set<UInt16>,
        effects: inout [CommitEffect]
    ) {
        for surface in snapshot.surfaces where changedWindowIds.contains(surface.windowId) {
            let previous = priorSnapshot?.content(for: surface.windowId)
            let reset = shouldResetScrollPresentation(previous: previous, next: surface.content)
            recordScrollTransition(windowId: surface.windowId, previous: previous, next: surface.content, reset: reset)
            if reset {
                effects.append(.application(.scrollPresentationReset(windowID: surface.windowId)))
            }
        }
        let contents = snapshot.windowContents
        if let priorSnapshot {
            for surface in priorSnapshot.surfaces where contents[surface.windowId] == nil {
                scrollEditHistory.removeValue(forKey: surface.windowId)
                if surface.content.scrollPresentation?.canPanHorizontally == true {
                    effects.append(.application(.scrollPresentationReset(windowID: surface.windowId)))
                }
            }
        }
        guiState.windowContents = contents
    }

    /// Carries out a settlement that published nothing: a rejection, a reference miss, or a frame the core dropped. The last-good publication stays; the core has already queued the status.
    private func settled(_ settlement: MingaFrameSettlement, frame: PendingFrame?) {
        if let frame {
            operationReadiness.reject(target: frame.target)
        }
        let lastGood = settlement.lastAppliedFrameSeq
        switch settlement.status {
        case .applied:
            // Only a frame Swift staged can be applied, so this is a frame Swift has nothing to publish for.
            PortLogger.error("The core applied frame \(settlement.frameSeq) that Swift did not stage")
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
            let description = frame?.refusal?.logDescription
                ?? GeneratedProtocol.FrameRejectionReason(rawValue: reason).map { "\($0)" }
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

    /// Runs the shell effects the core queued, in order, each once.
    private func applyCoreEffects() {
        for effect in frameAuthority.takeEffects() {
            apply(effect)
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
        }
    }

    /// Test seam: apply a single command directly to the presented state,
    /// bypassing the frame-transaction machinery. Production code never calls
    /// this; it routes through `dispatch`. Routing/setup tests use it to assert a
    /// command's mutation without bracketing every call in begin/commit.
    package func applyForTesting(_ command: RenderCommand) {
        applyImmediately(command)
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

    /// Install one domain command into the presented FrameState/GUIState and
    /// append any externally observable work to `effects`. It must NOT handle
    /// frame markers (begin/commit) — those drive the transaction state machine
    /// in `dispatch`/`commitTransaction`, not the presented state.
    private func apply(_ command: RenderCommand, effects: inout [CommitEffect]) {
        switch command {
        case .setCursorShape:
            // The editor-global cursor shape is frozen into the committed
            // snapshot's metadata during freeze; publication does not mirror it
            // back into FrameState (#2999 AC6).
            break

        case .presentationTarget, .presentationOperation, .resetProbe:
            // Correlation commands and inert pre-activation probes do not mutate state.
            break

        case .beginFrame, .commitFrame:
            // Frame markers drive the transaction state machine in `dispatch`,
            // not the presented state. They are intercepted before `apply` is
            // called and are never staged into a prepared transaction, so reaching
            // here means a routing bug.
            PortLogger.warn("Frame marker reached apply(_:); transaction routing bug")

        case .setTitle, .setWindowBg, .protocolError, .applicationQuitResponse,
             .agentDesktopNotification, .setFont, .setFontFallback, .clipboardWrite:
            // Shell effects come only from the core's effect queue (`apply(_: MingaCoreEffect)`); they are never staged.
            break

        case .setLinkCursor(let active):
            effects.append(.application(.linkCursorChanged(active)))

        case .guiFileLocationAction(let action):
            effects.append(.application(.nativeFileLocationAction(action)))

        case .guiDropResult(let result):
            effects.append(.application(.dropResult(result)))

        case .guiRequest:
            break

        case .registerFont(let id, let family):
            fontManager?.registerFont(id: id, name: family)
            registeredFontIds.insert(id)

        case .guiIndentGuides:
            // Indent guides are owned by the committed snapshot's surfaces; the
            // freeze builds them from staged state and publication never mirrors
            // them into FrameState (#2999 AC6).
            break

        case .guiLineSpacing(let spacing):
            let newSpacing = max(spacing, 1.0)
            frameState.lineSpacing = newSpacing
            if lastLineSpacing != newSpacing {
                lastLineSpacing = newSpacing
                effects.append(.application(.lineSpacingChanged(newSpacing)))
            }

        case .guiCursorAnimation(let enabled):
            effects.append(.application(.cursorAnimationChanged(enabled)))

        case .guiGutterSeparator(_, let r, let g, let b):
            let rgb: UInt32 = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            // Use the gutter fg color for the scroll indicator. The active gutter
            // column now lives on the committed snapshot's metadata (#2999 AC6).
            frameState.scrollIndicatorColor = rgb
            frameState.gutterSeparatorColor = rgb

        case .guiCursorline(let row, let r, let g, let b):
            let rgb: UInt32 = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            frameState.cursorlineRow = row
            frameState.cursorlineBg = rgb

        case .guiGutter, .guiTextPresentation, .guiResidentSemantics:
            // Gutter geometry and the active window are owned by the committed
            // snapshot's surfaces and metadata; publication never mirrors them
            // back into FrameState (#2999 AC6).
            break

        case .guiWindowContent(let data):
            let previous = guiState.windowContents[data.windowId]
            guiState.windowContents[data.windowId] = data
            let reset = shouldResetScrollPresentation(previous: previous, next: data)
            recordScrollTransition(windowId: data.windowId, previous: previous, next: data, reset: reset)
            if reset {
                effects.append(.application(.scrollPresentationReset(windowID: data.windowId)))
            }

        case .guiWindowOverlayDelta(let delta):
            guard let current = guiState.windowContents[delta.windowId] else { break }
            guard let updated = current.applyingOverlayDelta(delta) else { break }
            guiState.windowContents[delta.windowId] = updated

        case .guiWindowViewportDelta(let delta), .guiWindowRowsDelta(let delta):
            guard let current = guiState.windowContents[delta.windowId] else { break }
            guard current.contentEpoch == delta.contentEpoch else { break }
            guard let updated = current.applyingRowsDelta(delta) else {
                guiState.windowContents.removeValue(forKey: delta.windowId)
                scrollEditHistory.removeValue(forKey: delta.windowId)
                break
            }
            guiState.windowContents[delta.windowId] = updated
            let reset = shouldResetScrollPresentation(previous: current, next: updated)
            recordScrollTransition(windowId: delta.windowId, previous: current, next: updated, reset: reset)
            if reset {
                effects.append(.application(.scrollPresentationReset(windowID: delta.windowId)))
            }

        case .guiSplitSeparators:
            // Split separator geometry is frozen into the committed snapshot's
            // metadata during freeze; publication does not mirror it back into
            // FrameState (#2999 AC6).
            break
        }
    }

    // MARK: - Local presentation

    enum TransformKind {
        case offset
        case identity
    }

    private func shouldResetScrollPresentation(previous: GUIWindowContent?, next: GUIWindowContent) -> Bool {
        if next.scrollPresentation?.resetRequired == true { return true }
        guard let previous, previous !== next else { return false }
        guard let prev = previous.scrollPresentation else { return false }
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
            replay([.application(.scrollPresentationReset(windowID: windowId))])
        case .identity:
            break
        }
    }

    private func replay(_ effects: [CommitEffect]) {
        for effect in effects {
            switch effect {
            case .application(let applicationEffect):
                applicationEffectSink(applicationEffect)
            case .warningLog(let message):
                PortLogger.warn(message)
            }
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

// MARK: - Keyboard overlays from the chrome snapshot

extension CommandDispatcher {
    /// Applies which-key, the picker with its preview and selection, the act menu and the minibuffer from the snapshot this frame publishes. Each is applied only when the snapshot holds a command the previously published one does not share, which is exactly when a frame sent it; a surface the snapshot no longer holds is hidden.
    private func applyKeyboardOverlays(from chrome: MingaChromeSnapshot, impact: inout GUIFrameImpact) {
        if !chrome.hasSameWhichKey(as: committedChrome) {
            if let panel = chrome.whichKey {
                guiState.whichKeyState.update(Wire.WhichKey(panel))
            } else {
                guiState.whichKeyState.hide()
            }
            impact.formUnion(.windowOverlay)
        }
        if !chrome.hasSamePicker(as: committedChrome) {
            if let picker = chrome.picker {
                guiState.pickerState.update(picker)
            } else {
                guiState.pickerState.hide()
            }
            impact.formUnion(.windowOverlay)
        }
        if !chrome.hasSamePickerPreview(as: committedChrome) {
            if let lines = chrome.pickerPreview {
                guiState.pickerState.updatePreview(lines: lines.map { line in
                    line.map { Wire.PickerPreviewSegment(fgColor: $0.fg, bold: $0.bold, text: $0.text) }
                })
            } else {
                guiState.pickerState.clearPreview()
            }
            impact.formUnion(.windowOverlay)
        }
        if !chrome.hasSamePickerSelection(as: committedChrome), let selection = chrome.pickerSelection {
            guiState.pickerState.updateSelection(generation: selection.generation, selectedItemID: selection.selectedItemID)
            impact.formUnion(.windowOverlay)
        }
        if !chrome.hasSameActMenu(as: committedChrome) {
            let menu = chrome.actMenu.flatMap(Wire.ActMenu.init)
            if menu != nil { guiState.pickerState.discardNavigationPreview() }
            guiState.actMenuState.update(menu)
            impact.formUnion(.windowOverlay)
        }
        if !chrome.hasSameMinibuffer(as: committedChrome) {
            if let minibuffer = chrome.minibuffer {
                guiState.minibufferState.update(
                    visible: true, mode: MinibufferMode(rawValue: minibuffer.mode), cursorPos: minibuffer.cursorPos,
                    prompt: minibuffer.prompt, input: minibuffer.input, context: minibuffer.context,
                    selectedIndex: minibuffer.selectedIndex, totalCandidates: minibuffer.totalCandidates,
                    generation: minibuffer.generation,
                    rawCandidates: minibuffer.candidates.map {
                        Wire.MinibufferCandidate(
                            id: $0.id, matchScore: $0.matchScore, label: $0.label, description: $0.description,
                            annotation: $0.annotation, matchPositions: $0.matchPositions
                        )
                    }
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

private extension PickerState {
    /// Shows the picker the snapshot holds, as Swift's retired `gui_picker` decoder handed it over.
    func update(_ picker: MingaPicker) {
        let loadStatus: Wire.PickerLoadStatus = switch picker.loadStatus {
        case 1: .loading
        case 2: .error(picker.loadMessage)
        default: .ready
        }
        update(
            visible: true, selectedIndex: picker.selectedIndex, filteredCount: picker.filteredCount,
            totalCount: picker.totalCount, title: picker.title, query: picker.query, hasPreview: picker.hasPreview,
            rawItems: picker.items.map {
                Wire.PickerItem(
                    iconColor: $0.iconColor, flags: $0.flags, label: $0.label, description: $0.description,
                    annotation: $0.annotation, matchPositions: $0.matchPositions, activationID: $0.activationID,
                    status: $0.status, statusTone: Wire.PickerStatusTone(rawValue: $0.statusTone) ?? .absent,
                    group: $0.group, subgroup: $0.subgroup
                )
            },
            modePrefix: picker.modePrefix, loadStatus: loadStatus, queryGeneration: picker.queryGeneration,
            acknowledgedQueryEditSeq: picker.acknowledgedQueryEditSeq, activationGeneration: picker.activationGeneration,
            listRevision: picker.listRevision,
            empty: picker.empty.map { empty in
                Wire.EmptyList(
                    glyph: empty.glyph, title: empty.title, why: empty.why, selected: empty.selected,
                    actions: empty.actions.map { Wire.EmptyListAction(id: $0.id, key: $0.key, label: $0.label) }
                )
            },
            listKeys: picker.listKeys,
            keys: picker.keys.map { key in
                // `picker_key_preview`: 1 moves to the next row, 2 to the previous one, 3 completes the query.
                Wire.PickerKey(
                    codepoint: key.codepoint, modifiers: key.modifiers,
                    delta: key.preview == 1 ? 1 : key.preview == 2 ? -1 : 0, completesQuery: key.preview == 3
                )
            },
            enterSelects: picker.enterSelects,
            hints: picker.hints.map { Wire.KeyHint(keys: $0.keys, word: $0.word) },
            presentation: Wire.PickerPresentation(rawValue: picker.presentation) ?? .popup
        )
    }
}

// MARK: - Agent-workflow surfaces from the chrome snapshot

extension CommandDispatcher {
    /// Shows the tasks drawer, the agent queue, agent help and the conversation placement a published snapshot holds, each when a frame sent it, and hides a surface the snapshot no longer holds. Each value comes from a nonisolated projection of the snapshot, so this only assigns it.
    private func applyAgentSurfaces(from chrome: MingaChromeSnapshot, impact: inout GUIFrameImpact) {
        if !chrome.hasSameTasksDrawer(as: committedChrome) {
            guiState.tasksDrawerState.update(Wire.TasksDrawer.projected(from: chrome))
            impact.formUnion(.shell)
        }
        if !chrome.hasSameAgentQueue(as: committedChrome) {
            guiState.agentQueueState.update(Wire.AgentQueue.projected(from: chrome))
            impact.formUnion(.editor)
        }
        if !chrome.hasSameAgentHelp(as: committedChrome) {
            let groups = Wire.HelpGroup.projected(from: chrome)
            guiState.agentHelpState.update(visible: groups != nil, groups: groups ?? [])
            impact.formUnion(.editor)
        }
        if !chrome.hasSameSurfaceLayout(as: committedChrome) {
            guiState.agentChatState.placeConversation(GUICellRect.conversationPlacement(from: chrome))
            impact.formUnion(.editor)
        }
    }

    /// Whether `chrome` holds a task review, agent help, agent queue or surface layout the published snapshot does not share: the core-owned surfaces drawn in the editor.
    private func changesCoreEditorSurface(_ chrome: MingaChromeSnapshot) -> Bool {
        !chrome.hasSameTaskReview(as: committedChrome) || !chrome.hasSameAgentHelp(as: committedChrome)
            || !chrome.hasSameAgentQueue(as: committedChrome) || !chrome.hasSameSurfaceLayout(as: committedChrome)
            || !chrome.hasSameEmptyState(as: committedChrome) || !chrome.hasSameTheme(as: committedChrome)
    }

    /// Shows the agent chat the published conversation holds when a frame sent it, or hides it when that chat is hidden, with the pane target the same command carried, which the core's chrome holds. The chat comes from a nonisolated projection of the snapshots, so this only assigns it.
    private func applyAgentChat(
        from conversation: MingaConversationSnapshot, chrome: MingaChromeSnapshot?,
        impact: inout GUIFrameImpact, effects: inout [CommitEffect]
    ) {
        guard !conversation.hasSameChat(as: committedConversation) else { return }
        let state = guiState.agentChatState
        let wasVisible = state.visible
        if let chat = AgentChatProjection.projected(from: conversation, chrome: chrome) {
            state.update(
                visible: true, status: chat.status, model: chat.model,
                thinkingLevel: chat.thinkingLevel, prompt: chat.prompt, promptLineCount: chat.promptLineCount,
                promptCursorLine: chat.promptCursorLine, promptCursorCol: chat.promptCursorCol,
                promptMode: chat.promptMode, promptVisibleRows: chat.promptVisibleRows,
                promptCompletion: chat.promptCompletion,
                draftAttachmentCount: chat.draftAttachmentCount, draftAttachmentOffer: chat.draftAttachmentOffer,
                question: chat.question, stopTarget: chat.stopTarget,
                promptPresentation: chat.promptPresentation, queueTarget: chat.queueTarget,
                lifecycle: chat.lifecycle, composerHints: chat.composerHints,
                continueTarget: chat.continueTarget, promptFocused: chat.promptFocused
            )
            state.setTitle(chat.title)
            state.setContextUsage(chat.contextUsage)
            state.setPendingModelChange(chat.pendingModelChange)
            state.setThinkingOptions(chat.thinkingOptions)
            state.setPaneLabel(chat.paneLabel)
            state.setPaneTarget(chat.paneTarget)
            state.setReplyChrome(chat.replyChrome)
            state.setModelPill(chat.modelPill)
        } else {
            state.hide()
        }
        impact.formUnion([.shell, .editor])
        if state.visible != wasVisible {
            effects.append(.application(.agentChatVisibilityChanged(state.visible)))
        }
    }

    /// The task review document for `chrome`'s open review, built once per review command: a frame that sent no review keeps the committed document, and a metadata update merged onto the committed nodes reuses their index.
    private func taskReviewDocument(from chrome: MingaChromeSnapshot?) -> Wire.TaskReviewDocument? {
        guard let chrome else { return nil }
        if chrome.hasSameTaskReview(as: committedChrome) { return committedTaskReview }
        let previous = chrome.hasSameTaskReviewNodes(as: committedChrome) ? committedTaskReview : nil
        let projection = Wire.TaskReviewDocument.projected(from: chrome, reusing: previous)
        if let unshown = projection.unshown { PortLogger.warn(unshown) }
        committedTaskReview = projection.document
        return projection.document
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
    let promptPresentation: UInt64
    let queueTarget: AgentQueueTarget?
    let lifecycle: AgentChatLifecycle
    let composerHints: [AgentComposerHint]
    let continueTarget: AgentStopTarget?
    let promptFocused: Bool
    let title: String
    let contextUsage: AgentContextUsage?
    let pendingModelChange: String
    let thinkingOptions: [AgentThinkingOption]
    let paneLabel: AgentPaneLabel
    let paneTarget: AgentPaneTarget?
    let replyChrome: AgentChatReplyChrome
    let modelPill: String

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
            promptPresentation: chat.promptPresentation,
            queueTarget: chat.queueTarget.map { AgentQueueTarget(turn: AgentStopTarget($0), sequence: $0.sequence) },
            lifecycle: AgentChatLifecycle(chat.lifecycle),
            composerHints: chat.composerHints.map { AgentComposerHint(keys: $0.first, action: $0.second) },
            continueTarget: chat.continueTarget.map { AgentStopTarget($0) }, promptFocused: chat.inputFocused,
            title: chat.title,
            contextUsage: chat.contextUsage.map { AgentContextUsage(label: $0.first, detail: $0.second) },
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
            modelPill: chat.modelPill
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
    /// Shows completion, the hover popup with its offer, signature help and the float popup a published snapshot holds, each when a frame sent it, and hides a popup the snapshot no longer holds. A completion selection is reconciled once per selection command, whether or not it landed, so a stale one discards the local navigation preview as the Swift-decoded selection did. Each value comes from a nonisolated projection of the snapshot, so this only assigns it.
    private func applyEditorPopups(from chrome: MingaChromeSnapshot, impact: inout GUIFrameImpact) {
        if !chrome.hasSameCompletion(as: committedChrome) {
            if let completion = CompletionPopupProjection.projected(from: chrome) {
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
        if !chrome.hasSameCompletionSelection(as: committedChrome), let selection = CompletionSelectionProjection.projected(from: chrome) {
            guiState.completionState.updateSelection(
                generation: selection.generation, selectedItemID: selection.selectedItemID,
                documentation: selection.documentation
            )
            impact.formUnion(.editorOverlay)
        }
        if !chrome.hasSameHover(as: committedChrome) {
            if let hover = HoverPopupProjection.projected(from: chrome) {
                guiState.hoverPopupState.update(
                    visible: true, anchorRow: hover.anchorRow, anchorCol: hover.anchorCol,
                    focused: hover.focused, scrollOffset: hover.scrollOffset,
                    rawLines: hover.lines, openAction: hover.offer
                )
            } else {
                guiState.hoverPopupState.hide()
            }
            impact.formUnion(.editorOverlay)
        }
        if !chrome.hasSameSignatureHelp(as: committedChrome) {
            if let help = SignatureHelpProjection.projected(from: chrome) {
                guiState.signatureHelpState.update(
                    visible: true, anchorRow: help.anchorRow, anchorCol: help.anchorCol,
                    activeSignature: help.activeSignature, activeParameter: help.activeParameter,
                    rawSignatures: help.signatures
                )
            } else {
                guiState.signatureHelpState.hide()
            }
            impact.formUnion(.editorOverlay)
        }
        if !chrome.hasSameFloatPopup(as: committedChrome) {
            if let popup = FloatPopupProjection.projected(from: chrome) {
                guiState.floatPopupState.update(
                    visible: true, width: popup.width, height: popup.height, title: popup.title, lines: popup.lines
                )
            } else {
                guiState.floatPopupState.hide()
            }
            impact.formUnion(.windowOverlay)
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

/// The visible hover popup a chrome snapshot holds, with the offer the core paired with it.
struct HoverPopupProjection: Sendable {
    let anchorRow: UInt16
    let anchorCol: UInt16
    let focused: Bool
    let scrollOffset: UInt16
    let lines: [Wire.HoverLine]
    /// The paired offer, or `.hidden` when the core paired none, so an absent offer clears the footer.
    let offer: Wire.HoverOffer

    /// The hover popup `chrome` holds, or nil while it is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> HoverPopupProjection? {
        chrome.hover.map { hover in
            HoverPopupProjection(
                anchorRow: hover.anchorRow, anchorCol: hover.anchorCol, focused: hover.focused,
                scrollOffset: hover.scrollOffset, lines: hover.lines.map(Wire.HoverLine.init),
                offer: hover.offer.map(Wire.HoverOffer.init) ?? .hidden
            )
        }
    }
}

/// The visible signature help a chrome snapshot holds.
struct SignatureHelpProjection: Sendable {
    let anchorRow: UInt16
    let anchorCol: UInt16
    let activeSignature: UInt8
    let activeParameter: UInt8
    let signatures: [Wire.Signature]

    /// The signature help `chrome` holds, or nil while it is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> SignatureHelpProjection? {
        chrome.signatureHelp.map { help in
            SignatureHelpProjection(
                anchorRow: help.anchorRow, anchorCol: help.anchorCol,
                activeSignature: help.activeSignature, activeParameter: help.activeParameter,
                signatures: help.signatures.map { signature in
                    Wire.Signature(
                        label: signature.label, documentation: signature.documentation,
                        parameters: signature.parameters.map { Wire.SignatureParameter(label: $0.label, documentation: $0.documentation) }
                    )
                }
            )
        }
    }
}

/// The visible float popup a chrome snapshot holds.
struct FloatPopupProjection: Sendable {
    let width: UInt16
    let height: UInt16
    let title: String
    let lines: [String]

    /// The float popup `chrome` holds, or nil while it is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> FloatPopupProjection? {
        chrome.floatPopup.map { FloatPopupProjection(width: $0.width, height: $0.height, title: $0.title, lines: $0.lines) }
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

private extension Wire.HoverOffer {
    init(_ offer: MingaHoverOffer) {
        self.init(
            id: offer.id, showsActions: offer.flags & 0x01 != 0, canFocusDocument: offer.flags & 0x02 != 0,
            canCopyDocument: offer.flags & 0x04 != 0, canCloseDocument: offer.flags & 0x08 != 0,
            hasDocumentLinks: offer.flags & 0x10 != 0,
            openLabel: offer.openLabel, openKey: offer.openKey, actionsKey: offer.actionsKey
        )
    }
}

// MARK: - Sidebar surfaces from the chrome snapshot

extension CommandDispatcher {
    /// Shows the file tree, git status, the sidebar host and the Observatory a published snapshot holds, each when a frame sent it, and hides a surface the snapshot no longer holds. A file tree selection is reconciled once per selection command, whether or not it landed, so a stale one discards the local navigation preview as the Swift-decoded selection did. Each value comes from a nonisolated projection of the snapshot, so this only assigns it.
    private func applySidebarSurfaces(from chrome: MingaChromeSnapshot, impact: inout GUIFrameImpact, effects: inout [CommitEffect]) {
        if !chrome.hasSameFileTree(as: committedChrome) {
            switch FileTreeProjection.projected(from: chrome) {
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
        if !chrome.hasSameFileTreeSelection(as: committedChrome), let selection = FileTreeSelectionProjection.projected(from: chrome) {
            guiState.fileTreeState.updateSelection(generation: selection.generation, selectedId: selection.selectedID, focused: selection.focused)
            impact.formUnion(.shell)
        }
        if !chrome.hasSameGitStatus(as: committedChrome) {
            let status = GitStatusProjection.projected(from: chrome)
            for warning in status.warnings { effects.append(.warningLog(warning)) }
            switch status.panel {
            case .shown(let panel):
                guiState.gitStatusState.update(
                    repoState: panel.repoState, branchName: panel.branchName, ahead: panel.ahead, behind: panel.behind,
                    syncing: panel.syncing, entries: panel.entries, toast: panel.toast,
                    entryBasePath: panel.entryBasePath, entryBasePathIsLossy: panel.entryBasePathIsLossy,
                    lastCommitMessage: panel.lastCommitMessage, lastCommitMessageIsLossy: panel.lastCommitMessageIsLossy,
                    stashCount: panel.stashCount, toastID: panel.toastID,
                    panelID: panel.panelID, commitTargetID: panel.commitTargetID, cleanTree: panel.cleanTree
                )
            case .hidden(let syncing, let toast, let toastID):
                guiState.gitStatusState.hide(syncing: syncing, toast: toast, toastID: toastID)
            }
            impact.formUnion(.shell)
        }
        if !chrome.hasSameSidebars(as: committedChrome) {
            let host = SidebarHostProjection.projected(from: chrome)
            guiState.sidebarHostState.update(activeId: host.activeID, sidebars: host.sidebars)
            impact.formUnion(.shell)
        }
        if !chrome.hasSameObservatory(as: committedChrome) {
            if let nodes = Wire.ObservatoryNode.projected(from: chrome) {
                guiState.observatoryState.update(visible: true, rawNodes: nodes)
            } else {
                guiState.observatoryState.hide()
            }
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

/// Git status as `GitStatusState` takes it, with the warnings the core reported for the log.
///
/// The panel shows when the command names one, and otherwise keeps only its syncing state and toast, as the Swift-decoded command did. The core refuses a repo state, status, toast level or action the schema does not name, and has already dropped each entry of an unknown section, reporting it in `warnings`. The UI enums are written by hand, so the mapping is a version-skew guard, not validation: a value a newer schema adds that they lack fails an assertion in debug builds and tests, and in release falls back to the default the Swift decoder used (an error toast, no action, an unknown status, not a repo) or skips the entry of an unmapped section.
struct GitStatusProjection: Sendable {
    typealias Toast = (String, ToastLevel, ToastAction)

    enum Panel: Sendable {
        case shown(Shown)
        case hidden(syncing: Bool, toast: Toast?, toastID: UInt64)
    }

    struct Shown: Sendable {
        let repoState: GitRepoState
        let branchName: String
        let ahead: UInt16
        let behind: UInt16
        let syncing: Bool
        let entries: [GitStatusEntry]
        let toast: Toast?
        let entryBasePath: String
        let entryBasePathIsLossy: Bool
        let lastCommitMessage: String
        let lastCommitMessageIsLossy: Bool
        let stashCount: UInt16
        let toastID: UInt64
        let panelID: UInt64
        let commitTargetID: UInt64
        let cleanTree: Wire.EmptyList?
    }

    let panel: Panel
    let warnings: [String]

    /// The git status `chrome` holds; one no frame sent hides the panel with no toast.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> GitStatusProjection {
        guard let status = chrome.gitStatus else {
            return GitStatusProjection(panel: .hidden(syncing: false, toast: nil, toastID: 0), warnings: [])
        }
        let toast: Toast? = status.toast.map { t in
            (t.message, mapped(t.level, as: ToastLevel.self, else: .error), mapped(t.action, as: ToastAction.self, else: .none))
        }
        let toastID = status.toast?.id ?? 0
        guard status.panelID != 0 else {
            return GitStatusProjection(panel: .hidden(syncing: status.syncing, toast: toast, toastID: toastID), warnings: status.warnings)
        }
        let entries = status.entries.compactMap { raw -> GitStatusEntry? in
            guard let section = GitStatusSection(rawValue: raw.section) else {
                assertionFailure("GitStatusSection has no case for \(raw.section)")
                return nil
            }
            return GitStatusEntry(
                pathHash: raw.pathHash, section: section, status: mapped(raw.status, as: GitFileStatus.self, else: .unknown), path: raw.path,
                pathIsLossy: raw.pathIsLossy
            )
        }
        let shown = Shown(
            repoState: mapped(status.repoState, as: GitRepoState.self, else: .notARepo), branchName: status.branch,
            ahead: status.ahead, behind: status.behind, syncing: status.syncing, entries: entries, toast: toast,
            entryBasePath: status.entryBasePath, entryBasePathIsLossy: status.entryBasePathIsLossy,
            lastCommitMessage: status.lastCommitMessage, lastCommitMessageIsLossy: status.lastCommitMessageIsLossy, stashCount: status.stashCount,
            toastID: toastID, panelID: status.panelID, commitTargetID: status.commitTargetID,
            cleanTree: status.empty.title.isEmpty ? nil : Wire.EmptyList(status.empty)
        )
        return GitStatusProjection(panel: .shown(shown), warnings: status.warnings)
    }

    /// The hand-written UI case for a raw value the core accepted; a value the case list lacks is version skew, so it asserts and falls back to `fallback`.
    private nonisolated static func mapped<Value: RawRepresentable>(_ raw: UInt8, as _: Value.Type, else fallback: Value) -> Value where Value.RawValue == UInt8 {
        guard let value = Value(rawValue: raw) else {
            assertionFailure("\(Value.self) has no case for \(raw)")
            return fallback
        }
        return value
    }
}

/// The sidebar host a chrome snapshot holds, as `SidebarHostState` takes it.
struct SidebarHostProjection: Sendable {
    let activeID: String
    let sidebars: [Wire.SidebarMetadata]

    /// The host `chrome` holds, or an empty host when no frame sent one.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> SidebarHostProjection {
        let host = chrome.sidebars
        return SidebarHostProjection(activeID: host?.activeID ?? "", sidebars: (host?.sidebars ?? []).map(Wire.SidebarMetadata.init))
    }
}

extension Wire.ObservatoryNode {
    /// The processes of the visible Observatory `chrome` holds, or nil while it is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> [Wire.ObservatoryNode]? {
        chrome.observatory?.map(Wire.ObservatoryNode.init)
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

private extension Wire.SidebarMetadata {
    /// The sidebar as Swift's retired `gui_sidebars` decoder handed it over: flag bit 0 is visible, bit 1 focused, and badge 0xFFFF means no badge.
    init(_ sidebar: MingaSidebar) {
        self.init(
            id: sidebar.id, displayName: sidebar.displayName, semanticKind: sidebar.semanticKind, icon: sidebar.icon, order: sidebar.order,
            visible: sidebar.flags & 0x01 != 0, focused: sidebar.flags & 0x02 != 0, preferredWidth: sidebar.preferredWidth,
            badgeCount: sidebar.badgeCount == .max ? nil : sidebar.badgeCount
        )
    }
}

private extension Wire.ObservatoryNode {
    /// The node as Swift's retired `gui_observatory` decoder handed it over, with its sparkline samples scaled to 0...1.
    init(_ node: MingaObservatoryNode) {
        self.init(
            pid: node.pid, parentPid: node.parentPID, name: node.name, processClass: node.processClass, depth: node.depth,
            memory: node.memory, messageQueueLen: node.messageQueueLength, reductions: node.reductions,
            sparkline: node.samples.map { Float($0) / 65535.0 }
        )
    }
}

// MARK: - List drawers from the chrome snapshot

extension CommandDispatcher {
    /// Shows the extension overlays and panels a published snapshot holds, each when a frame sent it, and clears them when the snapshot no longer holds them. Each value comes from a nonisolated projection of the snapshot, so this only assigns it.
    private func applyExtensionChrome(from chrome: MingaChromeSnapshot, impact: inout GUIFrameImpact) {
        if !chrome.hasSameExtensionOverlay(as: committedChrome) {
            guiState.extensionOverlayState.update(Wire.ExtensionOverlayEntry.projected(from: chrome))
            impact.formUnion(.editorOverlay)
        }
        if !chrome.hasSameExtensionPanels(as: committedChrome) {
            guiState.extensionPanelState.update(Wire.ExtensionPanelEntry.projected(from: chrome))
            impact.formUnion([.shell, .windowOverlay])
        }
    }

    /// Applies the shell chrome the core committed: notifications, the edit timeline, the project home, settings and the menu bar, each only when a frame sent it again. Notifications, the timeline and the home clear when a keyframe leaves them out; settings and the menu bar keep their last value. Each value comes from a nonisolated projection of the snapshot, so this only assigns it.
    private func applyShellChrome(from chrome: MingaChromeSnapshot, impact: inout GUIFrameImpact) {
        if !chrome.hasSameNotifications(as: committedChrome) {
            guiState.notificationCenterState.update(rawNotifications: Wire.EditorNotification.projected(from: chrome))
            impact.formUnion(.windowOverlay)
        }
        if !chrome.hasSameEditTimeline(as: committedChrome) {
            let timeline = EditTimelineProjection.projected(from: chrome)
            guiState.editTimelineState.update(
                visible: timeline.visible, viewingIndex: timeline.viewingIndex,
                wireEntries: timeline.entries, wireFiles: timeline.files, generation: timeline.generation
            )
            impact.formUnion(.shell)
        }
        if !chrome.hasSameEmptyState(as: committedChrome) {
            if let home = EmptyStateProjection.projected(from: chrome) {
                guiState.emptyStateState.update(header: home.header, focusedId: home.focusedID, sections: home.sections)
            } else {
                guiState.emptyStateState.hide()
            }
            impact.formUnion([.shell, .editor])
        }
        if !chrome.hasSameConfigState(as: committedChrome), let config = Wire.ConfigState.projected(from: chrome) {
            guiState.settingsState.apply(configState: config)
        }
        if !chrome.hasSameMenuBar(as: committedChrome), let items = Wire.MenuBarItem.projected(from: chrome) {
            guiState.menuBarState.update(items)
        }
    }

    /// Shows the diagnostics, quickfix, output and install output drawers a published snapshot holds, each when a frame sent it, and hides a drawer the snapshot no longer holds. The core already kept or merged each drawer's rows; they are read again only when a frame changed them. Each value comes from a nonisolated projection of the snapshot, so this only assigns it.
    private func applyListDrawers(from chrome: MingaChromeSnapshot, impact: inout GUIFrameImpact) {
        if !chrome.hasSameDiagnosticsDrawer(as: committedChrome) {
            let state = guiState.diagnosticsDrawerState
            if let drawer = Wire.DiagnosticsDrawer.projected(from: chrome, previous: committedChrome, heldRows: state.drawer.rows) {
                state.update(drawer)
            } else {
                state.hide()
            }
            impact.formUnion(.shell)
        }
        if !chrome.hasSameQuickfixDrawer(as: committedChrome) {
            let state = guiState.quickfixDrawerState
            if let drawer = Wire.QuickfixDrawer.projected(from: chrome, previous: committedChrome, heldRows: state.drawer.rows) {
                state.update(drawer)
            } else {
                state.hide()
            }
            impact.formUnion(.shell)
        }
        if !chrome.hasSameOutputDrawer(as: committedChrome) {
            let state = guiState.outputDrawerState
            if let drawer = OutputDrawerProjection.projected(from: chrome, previous: committedChrome) {
                state.update(drawer.presentation, rows: drawer.rows)
            } else {
                state.hide()
            }
            impact.formUnion([.shell, .windowOverlay])
        }
        if !chrome.hasSameInstallOutputDrawer(as: committedChrome) {
            let state = guiState.installOutputDrawerState
            if let drawer = InstallOutputDrawerProjection.projected(from: chrome, previous: committedChrome) {
                state.update(drawer.presentation, lines: drawer.lines)
            } else {
                state.hide()
            }
            impact.formUnion(.shell)
        }
    }
}

extension Wire.DiagnosticsDrawer {
    /// The drawer `chrome` holds, or nil while it is hidden. `heldRows` are the committed drawer's rows, kept when `chrome` holds the very rows `previous` does.
    nonisolated static func projected(
        from chrome: MingaChromeSnapshot, previous: MingaChromeSnapshot?, heldRows: [Wire.DiagnosticDrawerRow]
    ) -> Wire.DiagnosticsDrawer? {
        guard let drawer = chrome.diagnosticsDrawer else { return nil }
        let rows = chrome.hasSameDiagnosticsDrawerRows(as: previous)
            ? heldRows
            : chrome.diagnosticsDrawerRows.map {
                Wire.DiagnosticDrawerRow(id: $0.id, severity: $0.severity, message: $0.message, location: $0.location, producer: $0.producer)
            }
        return Wire.DiagnosticsDrawer(
            offer: drawer.offer, focused: drawer.focused != 0, selectedID: drawer.selectedID, title: drawer.title,
            hints: drawer.hints.map { Wire.TasksDrawer.Hint(key: $0.key, label: $0.label) },
            empty: drawer.empty.title.isEmpty ? nil : Wire.EmptyList(drawer.empty), rows: rows
        )
    }
}

extension Wire.QuickfixDrawer {
    /// The drawer `chrome` holds, or nil while it is hidden. `heldRows` are the committed drawer's rows, kept when `chrome` holds the very rows `previous` does.
    nonisolated static func projected(
        from chrome: MingaChromeSnapshot, previous: MingaChromeSnapshot?, heldRows: [Wire.QuickfixDrawerRow]
    ) -> Wire.QuickfixDrawer? {
        guard let drawer = chrome.quickfixDrawer else { return nil }
        // A quickfix row's id is its index plus one.
        let rows = chrome.hasSameQuickfixDrawerRows(as: previous)
            ? heldRows
            : chrome.quickfixDrawerRows.enumerated().map {
                Wire.QuickfixDrawerRow(id: UInt32($0.offset + 1), location: $0.element.location, text: $0.element.text)
            }
        return Wire.QuickfixDrawer(
            offer: drawer.offer, focused: drawer.focused != 0, selectedID: drawer.selectedID, currentID: drawer.currentID,
            title: drawer.title, hints: drawer.hints.map { Wire.TasksDrawer.Hint(key: $0.key, label: $0.label) }, rows: rows
        )
    }
}

/// The visible output drawer a chrome snapshot holds, as `OutputDrawerState` takes it.
struct OutputDrawerProjection: Sendable {
    let presentation: OutputDrawerState.Presentation
    /// The rows read from the snapshot, or nil when it holds the very rows `previous` does, so the state keeps its own.
    let rows: OutputDrawerState.Rows?

    /// The drawer `chrome` holds, or nil while it is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot, previous: MingaChromeSnapshot?) -> OutputDrawerProjection? {
        chrome.outputDrawer.map { drawer in
            OutputDrawerProjection(
                presentation: OutputDrawerState.Presentation(drawer),
                rows: chrome.hasSameOutputDrawerRows(as: previous) ? nil : OutputDrawerState.Rows(chrome.outputDrawerRows)
            )
        }
    }
}

/// The visible install output drawer a chrome snapshot holds, as `InstallOutputDrawerState` takes it.
struct InstallOutputDrawerProjection: Sendable {
    let presentation: InstallOutputDrawerState.Presentation
    /// The lines read from the snapshot, or nil when it holds the very lines `previous` does, so the state keeps its own.
    let lines: InstallOutputDrawerState.Lines?

    /// The drawer `chrome` holds, or nil while it is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot, previous: MingaChromeSnapshot?) -> InstallOutputDrawerProjection? {
        chrome.installOutputDrawer.map { drawer in
            InstallOutputDrawerProjection(
                presentation: InstallOutputDrawerState.Presentation(drawer),
                lines: chrome.hasSameInstallOutputDrawerLines(as: previous) ? nil : InstallOutputDrawerState.Lines(chrome.installOutputDrawerLines)
            )
        }
    }
}

private extension InstallOutputDrawerState.Lines {
    /// The core's lines, read from the snapshot that holds them as the view asks for each.
    init(_ lines: MingaInstallOutputLines) {
        self.init(count: lines.count, line: { index in
            let line = lines[index]
            return InstallOutputDrawerState.Line(id: line.id, text: line.text)
        }, id: lines.id(at:))
    }
}

private extension InstallOutputDrawerState.Presentation {
    init(_ drawer: MingaInstallOutputDrawer) {
        // The wire decoder refuses an unknown stage or hint action, so the fallbacks are never taken.
        self.init(
            offer: drawer.offer, focused: drawer.focused, name: drawer.name, stage: Stage(rawValue: drawer.stage) ?? .waiting,
            stageLabel: drawer.stageLabel, caption: drawer.caption,
            hints: drawer.hints.compactMap { hint in Hint.Action(rawValue: hint.action).map { Hint(action: $0, key: hint.key, label: hint.label) } },
            follow: drawer.follow, selectedID: drawer.selectedID, markedID: drawer.markedID
        )
    }
}

private extension OutputDrawerState.Rows {
    /// The core's rows, read from the snapshot that holds them as the view asks for each.
    init(_ rows: MingaOutputDrawerRows) {
        self.init(count: rows.count, row: { index in
            let row = rows[index]
            return Wire.OutputDrawerRow(
                id: row.id, level: MessageLevel(rawValue: row.level), subsystem: MessageSubsystem(rawValue: row.subsystem),
                tsSecs: row.tsSecs, hasSource: row.hasSource, text: row.text
            )
        }, id: rows.id(at:))
    }
}

private extension OutputDrawerState.Presentation {
    init(_ drawer: MingaOutputDrawer) {
        self.init(
            offer: drawer.offer, streamInstance: drawer.streamInstance, focused: drawer.focused, title: drawer.title,
            levelMask: drawer.levelMask, subsystemMask: drawer.subsystemMask, query: drawer.query, selectedID: drawer.selectedID,
            follow: drawer.follow, heightPercent: drawer.heightPercent, anchorID: drawer.anchorID,
            resumeGeneration: drawer.resumeGeneration, scrollSequence: drawer.scrollSequence,
            levelLabel: drawer.levelLabel, subsystemLabel: drawer.subsystemLabel, filtersChanged: drawer.filtersChanged
        )
    }
}

extension Wire.EditorNotification {
    /// The notification cards `chrome` holds, or none when a keyframe left them out.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> [Wire.EditorNotification] {
        (chrome.notifications ?? []).map(Wire.EditorNotification.init)
    }
}

/// The edit timeline a chrome snapshot holds, as `EditTimelineState` takes it.
struct EditTimelineProjection: Sendable {
    let visible: Bool
    let viewingIndex: UInt16
    let entries: [Wire.TimelineEntry]
    let files: [Wire.TimelineFile]
    let generation: UInt32

    /// The timeline `chrome` holds, or the hidden timeline when a keyframe left it out.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> EditTimelineProjection {
        guard let timeline = chrome.editTimeline else {
            return EditTimelineProjection(visible: false, viewingIndex: 0xFFFF, entries: [], files: [], generation: 0)
        }
        return EditTimelineProjection(
            visible: timeline.visible, viewingIndex: timeline.viewingIndex,
            entries: timeline.entries.map {
                Wire.TimelineEntry(entryID: $0.entryID, index: $0.index, toolName: $0.toolName, timestampDelta: $0.timestampDelta)
            },
            files: timeline.files.map {
                Wire.TimelineFile(path: $0.path, entryCount: $0.entryCount, linesAdded: $0.linesAdded, linesRemoved: $0.linesRemoved, reviewStatus: $0.reviewStatus)
            },
            generation: timeline.generation
        )
    }
}

/// The visible project home a chrome snapshot holds, as `EmptyStateState` takes it.
struct EmptyStateProjection: Sendable {
    let header: Wire.EmptyStateHeader
    let focusedID: String
    let sections: [Wire.EmptyStateSection]

    /// The home `chrome` holds, or nil while it is hidden.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> EmptyStateProjection? {
        chrome.emptyState.map { home in
            EmptyStateProjection(
                header: Wire.EmptyStateHeader(title: home.title, path: home.path, status: home.status, note: home.note),
                focusedID: home.focusedID, sections: home.sections.map(Wire.EmptyStateSection.init)
            )
        }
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

extension Wire.ExtensionPanelEntry {
    /// The extension panels `chrome` holds, or none when no frame sent them.
    nonisolated static func projected(from chrome: MingaChromeSnapshot) -> [Wire.ExtensionPanelEntry] {
        (chrome.extensionPanels ?? []).map(Wire.ExtensionPanelEntry.init)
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

private extension Wire.ExtensionPanelEntry {
    init(_ panel: MingaExtensionPanel) {
        self.init(
            extensionName: panel.extensionName, panelID: panel.panelID, title: panel.title,
            position: panel.position, sizeType: panel.sizeType, sizeValue: panel.sizeValue,
            visible: panel.visible, blocks: panel.blocks.map(Wire.PanelContentBlock.init)
        )
    }
}

private extension Wire.PanelContentBlock {
    init(_ block: MingaExtensionPanelBlock) {
        switch block {
        case .text(let text):
            self = .text(text)
        case .styledText(let runs):
            self = .styledText(runs: runs.map {
                (text: $0.text, r: UInt8(($0.fg >> 16) & 0xFF), g: UInt8(($0.fg >> 8) & 0xFF), b: UInt8($0.fg & 0xFF), bold: $0.bold, italic: $0.italic)
            })
        case .table(let columns, let rows, let selected):
            self = .table(columns: columns, rows: rows, selected: selected)
        case .keyValue(let pairs):
            self = .keyValue(pairs: pairs.map { (key: $0.key, value: $0.value) })
        case .separator:
            self = .separator
        case .progress(let label, let percent):
            self = .progress(label: label, percent: Float(percent) / 100.0)
        case .tree, .unknown:
            // The panel has never drawn a tree from the wire; it shows nothing for one, as for content the BEAM could not map.
            self = .unknown
        }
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
