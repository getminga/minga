---- MODULE FrameProtocol ----
(***************************************************************************)
(* First-principles formal specification of Minga's frame transaction      *)
(* protocol across the BEAM editor core and its native frontends (macOS    *)
(* Swift/Metal and Linux Rust/GTK4).                                       *)
(*                                                                         *)
(* Models the ideal semantic protocol contract (not current bugs or        *)
(* frontend exemptions):                                                   *)
(*   - One Manager Port-admitted frame identity, independent of the       *)
(*     Renderer lease and of the frontend's last observed publication.     *)
(*   - Recovery-only ResetProbe/Ready fences lost results on live pipes    *)
(*     without discarding the displayed frame or ordinary controls.        *)
(*   - Bounded OutputPressure retention, coalescing, and pure              *)
(*     back-pressure for retained controls on slow readers.                *)
(*   - Decoupled frontend reader-slot-main-writer lifecycle with explicit  *)
(*     4-state admission ownership (free -> reader -> slot -> main) and    *)
(*     strictly monotonic frame_seq per connection across all frontends.   *)
(*   - The same ordered handshake covers macOS connected Manager restart;  *)
(*     a fresh-pipe reconnect has no inherited transaction evidence.       *)
(*   - Scoped window_ref_miss targeted same-generation replacement and     *)
(*     keyframe fallback when the missed window is no longer present.      *)
(*   - Resource-policy terminal rejection, one-shot local adaptation       *)
(*     evidence driving distinct adapted-payload retries with explicit     *)
(*     adapted disposition, and unconditional terminal halt on terminal    *)
(*     rejection or repeated resource_policy failure.                      *)
(*                                                                         *)
(* Action-to-code mapping (BEAM / macOS Swift / Rust GTK4):                *)
(*   SubmitIntent                                                          *)
(*     BEAM: MingaEditor.render/1, MingaEditor.Renderer.Server.{cast_snapshot/3, *)
(*           cast_recovery/4, render_sync/3, request_recovery/3}           *)
(*   RendererRender                                                        *)
(*     BEAM: MingaEditor.Renderer.FrameHandler.{enqueue/4, render_sync/4,  *)
(*           run/3}, MingaEditor.Renderer.State.schedule_frame/3,          *)
(*           MingaEditor.Renderer.BufferChanges.{prepare/2, commit/3,      *)
(*           invalidate_window/2},                                         *)
(*           Minga.Frontend.Adapter.GUI.{encode/2, encode_checked/2}       *)
(*   ManagerWriteProbe                                                     *)
(*     BEAM: Frontend.Manager/OutputHandler, ordered reset for #5719 and   *)
(*           #5720 (target behavior, not yet implemented at this base).    *)
(*     macOS: target behavior on neither frontend yet. The probe crosses the same reader, handoff and main steps as a frame, and because the shared core owns frame identity after #5802 the reset retires the identity held by the MingaCore session (rust/minga-macos-core/src/state.rs), not a Swift copy of it. *)
(*     GTK:   connection::{reader,handoff,writer}, app.rs                  *)
(*   ManagerWrite                                                          *)
(*     BEAM: MingaEditor.Frontend.Manager.{send_commands/2,                *)
(*           send_render_commands/2},                                      *)
(*           MingaEditor.Frontend.Manager.State,                           *)
(*           MingaEditor.Frontend.Manager.OutputPressure.admitted/1,       *)
(*           MingaEditor.Frontend.Emit.{emit/4, emit/5, frame_base/4}      *)
(*   ManagerWriteControl                                                   *)
(*     BEAM: MingaEditor.Frontend.Manager.OutputHandler.retry/2,           *)
(*           MingaEditor.Frontend.Manager.OutputPressure.{next_control/1,  *)
(*           control_admitted/2}                                           *)
(*   OutputBudgetExpires / QueueFrameBudget / ExpireFrameWrite             *)
(*     BEAM: MingaEditor.Frontend.Manager.OutputPressure.classify_timeout/4*)
(*           (ideal retained control stays pure back-pressure; current     *)
(*           output_pressure.ex kills transport at output_unresponsive_ms) *)
(*   PipeDrains                                                            *)
(*     BEAM: MingaEditor.Frontend.Manager.handle_info({:retry_frontend_output, token}, state) *)
(*   The macOS rows below name the owners after #5802, where the shared Rust core (rust/minga-macos-core) frames the stream, decides every frame's commit alone and builds its status (#5957 removed Swift's decoder and its content and resource-weight verdict, so Swift passes the core no verdict). The contract the macOS code must keep is under "macOS commit authority" after this table. *)
(*   ClientRead                                                            *)
(*     macOS: macos/Sources/Protocol/ProtocolReader.swift (admission sem   *)
(*            acquire + readLoop on the reader thread), driving a Rust framer handle that is separate from the session: rust/minga-macos-core/src/stream.rs PacketAssembler::next_packet_deliveries through rust/minga-macos-core/src/ffi.rs, which yields the packet's minga_model::connection::Delivery items. *)
(*            Swift does not decode the packet. When the Rust framer fails (a decode failure, or a transaction it abandoned for growing past its resource limits, PacketAssembler's over_budget), its Delivery::Failed decides the status. *)
(*     Rust:  rust/minga-model/src/connection/handoff.rs Slot::acquire     *)
(*            + rust/minga-model/src/connection/reader.rs {read_transaction, read_packet} *)
(*   ClientPrepare (macOS, #5804)                                          *)
(*     macOS: on the reader thread, still holding admission, macos/Sources/Protocol/ProtocolReader.swift calls FramePreparer.prepare (macos/Sources/Renderer/FramePreparation.swift), which settles the packet's deliveries on its fork of the session's state through minga_core_fork_prepare (rust/minga-macos-core/src/ffi/prepared.rs, state.rs Settled::prepare). *)
(*            Settled::prepare runs the same Settled::settle as the ordinary path, on a copy, and commits nothing. Each step records the token of the state it was settled on (its base) and the state it left; the fork then advances to that state unless a resync happened meanwhile (FramePreparer's generation fence). *)
(*     Rust:  no equivalent; GTK settles on its main loop (ClientApply).   *)
(*   ClientHandoff                                                         *)
(*     macOS: macos/Sources/Protocol/ProtocolEventHandoff.swift, the one-slot handoff, carrying one event per packet: the Rust deliveries and the packet the reader prepared from them (InboundPacket.prepared), and nothing Swift decoded. *)
(*     Rust:  rust/minga-model/src/connection/handoff.rs Slot::offer       *)
(*   ClientInstall (macOS, #5804)                                          *)
(*     macOS: CommandDispatcher.install (macos/Sources/Renderer/CommandDispatcher.swift) calls frameAuthority.install (macos/Sources/Protocol/FrameCommitAuthority.swift), which is minga_core_install in ffi/prepared.rs and MingaCore::install in state.rs. *)
(*            The session takes the step's state only while its own token is the step's base and no delivery is waiting to be settled before it; Swift then publishes the prepared publication, runs the step's effects and writes the step's statuses, as for ClientApply. *)
(*   ClientApply                                                           *)
(*     macOS: rust/minga-macos-core/src/state.rs MingaCore, taking deliveries instead of bytes, calls rust/minga-model/src/model.rs Model::handle_checked (validate, then the check, then publish and status in frame.rs). *)
(*            Its check closure is rust/minga-frontend-core/src/chrome.rs Chrome::stage alone, as on GTK. Swift settles each delivery through minga_core_settle_step in rust/minga-macos-core/src/ffi.rs, called from macos/Packages/MingaRustCore/Sources/MingaRustCore/MingaCoreSession.swift, and passes no verdict of its own: the core's validate, Chrome::stage and framer limits are the only checks on a frame's content and resource weight. *)
(*            After #5804 this is the fallback for a prepared step whose base is not the session's token: CommandDispatcher.fallBack hands the rest of the packet to the session (minga_core_receive_prepared), settles it with minga_core_settle_step, and resyncs the reader's fork to the state it left (FramePreparer.resync). With PrepareOnReader off it is the only macOS path, as before #5804. *)
(*            Swift side: macos/Sources/Renderer/CommandDispatcher.swift publishes the presentation it builds from the core's committed snapshot and effects (macos/Sources/Renderer/PreparedFrameTransaction.swift) only when the core's status is frame_applied, and runs reject side effects (resync overlay, keyframe request) from the core's status. *)
(*            Swift no longer checks frame identity (commit without begin, commit sequence, not increasing, base mismatch) and keeps no lastCommitted* or lastTerminalRejection state. *)
(*     Rust:  rust/minga-gtk/src/app.rs,                                   *)
(*            rust/minga-model/src/model.rs Model::{apply_checked, publish}, *)
(*            rust/minga-model/src/connection/handoff.rs Slot::take,       *)
(*            rust/minga-model/src/frame.rs frame::validate, window.rs,    *)
(*            rust/minga-frontend-core/src/chrome.rs, authorship.rs        *)
(*   ClientApply on a control item (Delivery::Commands)                    *)
(*     macOS: rust/minga-macos-core/src/state.rs MingaCore applies minga_frontend_core::effect_of to each command, queues the effects Swift drains once, and sends no status. *)
(*     Rust:  rust/minga-gtk/src/app.rs, the same effect_of path, no status. *)
(*   ClientAcknowledge                                                     *)
(*     macOS: the status Model::handle_checked returned, encoded by rust/minga-macos-core/src/encode.rs into the MingaCore outbound queue (minga_core_take_outbound in ffi.rs) and written through macos/Sources/Protocol/ProtocolConnection.swift; CommandDispatcher releases reader admission after Swift has published or rejected. *)
(*     Rust:  rust/minga-gtk/src/app.rs +                                  *)
(*            rust/minga-model/src/connection/handoff.rs Slot::release     *)
(*   ClientWrite                                                           *)
(*     macOS: macos/Sources/Protocol/ProtocolConnection.swift +            *)
(*            ProtocolWriter.swift (the stdout writer queue)               *)
(*     Rust:  rust/minga-model/src/connection/writer.rs                    *)
(*   ManagerReceive                                                        *)
(*     BEAM: MingaEditor.Frontend.Manager.handle_info({port, {:data, _}}), *)
(*           MingaEditor.Frontend.Manager.OutputHandler.{frame_applied/4,  *)
(*           frame_rejected/6, window_ref_miss/5, request_keyframe/4},     *)
(*           MingaEditor.Frontend.Manager.OutputPressure.{acknowledge/3,   *)
(*           accept_rejection/5, accept_window_ref_miss/4,                 *)
(*           correlate_recovery_request/3, reset_connection_state/1},      *)
(*           exact admitted result and active last_rejected_generation     *)
(*           with observed publication context                             *)
(*   RendererReceive                                                       *)
(*     BEAM: MingaEditor.Renderer.Server.handle_cast/2, AckHandler,        *)
(*           RecoveryHandler.request/3, RecoveryDecision, RejectionState,  *)
(*           MingaEditor.Renderer.State.note_rejected_generation/2         *)
(*   QueueTimeout / Timeout / RendererReceiveExpiry                        *)
(*     BEAM: Renderer.AckLease / RecoveryHandler; Manager retains written   *)
(*           identity and owns the reset gate until exact Ready (#5720).   *)
(*   RecordAdaptation                                                      *)
(*     BEAM: MingaEditor.Renderer.State.record_adaptation/5                *)
(*   FrontendManualRetry                                                   *)
(*     macOS: macos/Sources/Recovery/RecoveryManager.swift,                *)
(*            macos/Sources/Views/Overlays/ResyncState.swift,              *)
(*            macos/Sources/Views/Overlays/ResyncOverlay.swift             *)
(*            After #5802 the resync state is set and cleared from Rust's status, and the last good frame_seq the request carries is MingaCore's committed identity (minga_core_frame_identity in ffi.rs). *)
(*     Rust:  Ideal manual keyframe request UI on resync (missing in GTK)  *)
(*   ClientApply("decode_fail" / "kf_ref_miss" / "ref_miss_*" /            *)
(*               "resource_policy_terminal" / "resource_policy_adapted")   *)
(*     Environment faults during frame decode/validation (lost retained    *)
(*     ref, decode corruption, resource ceiling breach)                    *)
(*     "decode_fail" stands for every retryable rejection decided after the identity checks pass, whatever its reason: a decode failure in the Rust framer, or a content rejection from Rust's validate or Chrome::stage. On both frontends the shared core is the only validator, so there is no second verdict that could add a rejection or disagree with it. *)
(*     "ref_miss_*" is a reference miss the shared core sees (Chrome::stage on a delta's retained document), which it answers with window_ref_miss naming that window; on a keyframe it is "kf_ref_miss", a frame_rejected. *)
(*     "resource_policy_terminal" is the shared core's own resource refusal: on macOS the Rust framer abandons a transaction that grows past its limits (rust/minga-macos-core/src/stream.rs over_budget), and MingaCore answers it as resource_policy with the terminal disposition. Neither frontend sends the adapted disposition today, because frame::status maps resource_policy only to terminal; "resource_policy_adapted" stays as the BEAM's side of the contract, and allowing it only adds runs. *)
(*   PipeStalls / EmitControl                                              *)
(*     Environment faults: full OS pipe, queued non-frame control batches  *)
(*   RendererCrash / TransportReconnect / ConnectedManagerRestart          *)
(*     BEAM: MingaEditor.Supervisor (:rest_for_one), BEAMProcessManager,   *)
(*           Renderer.State.reserve_recovery_context                       *)
(*     macOS TransportReconnect (ResetFrontendState with ConnectionOwned): CommandDispatcher.replaceConnection and a fresh MingaCore committed model, framer, outbound queue and effect queue for the new connection, with the one live MingaCoreSession reset or replaced. *)
(*            After #5804 replaceConnection also gives the session a fresh Settled with a new token (MingaCore::replace_connection) and resyncs the reader's fork to it (FramePreparer.resync). FramePreparer's generation fence (ResyncFencesPreparation) keeps out a preparation that read the fork before the resync, but not one the old reader starts after it (RetiredReaderPrepares, point 9). The same applies to OutputBudgetExpires' transport kill. *)
(***************************************************************************)
\* macOS commit authority (#5802, Option A). This is what lets one ClientApply and one ClientAcknowledge step stand for the macOS code once the shared core decides commit.
\* 1. The commit decision and the status come only from Model::handle_checked in the MingaCore session. The core settles alone: Swift passes it no verdict, so a frame commits exactly when Rust's validate and Chrome::stage accept it and the framer kept it within its resource limits. This is the behaviour the model already had, because every rejection it allows is one the core can reach by itself, and a Swift that always accepted changed no status.
\* 2. Rust's committed model, the Swift presentation built from it and the effects of a committed frame publish in the same main-thread turn, and reader admission is released only after that turn, so no later frame can be read, let alone applied, against a half-published state. That is why ClientApply is one atomic step here.
\*    Rust may build the status early, but it stays private to the session (cPendingAck) until Swift has published or rejected and the frame's effects have run. Only then is it handed to the writer queue (ClientAcknowledge appends to cOut), because the writer (ProtocolWriter) drains on its own queue and the BEAM would otherwise advance its base on a frame Swift has not published (AckAfterPublish). Holding reader admission alone does not prevent that.
\* 3. One packet can carry several deliveries (a run of out-of-transaction commands, then a frame). The main thread handles them in wire order within one admission and hands their statuses to the writer in that order, each after its own publication, which is the same as consecutive ClientApply steps with the reader held back.
\* 4. Every frame of the current connection epoch is answered with exactly one status for its own identity, including a repeated terminal rejection: Model::publish and frame::status keep no record of earlier rejections, so nothing is suppressed. Swift's lastTerminalRejection goes away with #5802. The model needs no suppression: IdentityMovesForward and the FIFO pipe mean the frontend never decides the same identity twice in one epoch, and Progress and TerminalFailureStopsUnchangedRetry hold with one status per frame. StatusPerItem checks this rule.
\* 5. Commands outside a transaction (Delivery::Commands, the "control" item here) apply their effects through effect_of and send no status. The core ignores a command it has no effect for. Swift acts on such a command (a file dialog request, a presentation operation) only through the effect the core queued for it, because it decodes nothing itself, and never by sending a status. This differs from Swift before #5802, which answered an unsanctioned out-of-transaction command (presentation_target or any other frame-only opcode) with frame_rejected out_of_transaction_command, a commit_frame with no open frame with frame_rejected commit_sequence_mismatch, and both with a local resync. The shared core's behaviour wins, so no status is sent for them. A decode failure outside a transaction is likewise unanswered, and a failed transaction produces no further rejections: Assembler::fail skips the rest of the packet that failed, and in later packets Assembler::discard drops commands until whichever comes first, the failed frame's own commit_frame (which it consumes) or the next begin_frame. Commands after that commit_frame come out as Delivery::Commands and apply their effects.
\* 6. A length prefix over MAX_PACKET_BYTES (stream.rs StreamError::PacketTooLarge) ends the connection, as Swift's ProtocolReader and the GTK reader do today; it is a TransportReconnect here, never a status. The framer belongs to its connection, so a reconnect starts a new one (ConnectionOwned).
\*
\* macOS prepare and install (#5804). The reader thread settles each packet ahead of time on a fork of the session's state, and the main thread installs the result; this is an optimistic step, so the model carries the fork (pFork), the prepared step (cPrep) and the token comparison (pForkTok, cPrep.cur) explicitly instead of folding them into ClientApply.
\* 7. Settled::token names one exact state: every settlement, reset and replaced connection gives the state a token no state has had before. The model keeps only what the comparison needs, whether a token is the session's, the in-flight step's result, or neither, which is exact because a fresh token never equals a live one. TokenNamesState checks that equal tokens mean equal states.
\* 8. ClientPrepare settles the delivery on the fork with SettleOn, the same function ClientApply uses on the session (both are Settled::settle), and the fork advances to the result. ClientInstall takes the prepared result only when the step's base is the session's token (InstallChecksBase). Any other step falls back to ClientApply on the session's own state and resyncs the fork to it. MainStepSettlesOnSession checks that either path leaves the session exactly where settling the delivery on the session's state would have, which is what lets ClientApply's properties speak for the macOS main thread.
\* 9. Within one transport the reader prepares only after the main thread has finished the previous packet, so the fork is the session's state whenever a step is prepared, and the token check refuses nothing (StaleBaseNeedsReconnect). A replaced transport breaks that. ProtocolConnection.replacing stops the old reader and then resyncs the fork, but stop() only wakes the reader: one that has already read a packet body still calls prepare on the shared FramePreparer, reads the resynced fork and generation, and its result passes the generation fence (RetiredReaderPrepares). The fork then holds the fresh state plus an old-connection packet, and the new connection's next step is based on a token the session never had. The token check is what sends that step to the ordinary settle, so it is load-bearing across a reconnect. bugs/prepared-install-skips-base-check.cfg removes only the token check and the session installs that state. The generation fence still matters for a preparation that read the fork before the resync and finishes after it; checks/prepared-resync-race-macos.cfg removes the fence and shows the token check covers that case too.
\* 10. Three parts of #5804 are abstracted. MingaCore::install also refuses while a delivery is waiting in the session; that queue is empty at every install, because a fallback settles the rest of its packet in the same turn, and a turn cut short by a retired or replaced connection drops every later packet of that connection (CommandDispatcher.dispatch(_:connectionID:)) and replace_connection clears the queue. Swift's own fallback when its prepared presentation's base is not the published one settles the same delivery on the same state, so it leaves the same session state as an install and only renames tokens; the model does not take it separately. A packet of several deliveries is prepared as a chain, each step on the one before it, and a fallback takes the rest of the packet, so it is the same as consecutive prepare and install pairs with the reader held back, as in point 3.
\* 11. The connection-epoch filter is the dispatch boundary (DroppedAtDispatch, DispatchOn), not part of SettleOn, because Settled::settle has no notion of a connection. So the fork settles an old connection's frame like any other, and a packet dropped at dispatch leaves the fork holding the result prepared from it, which the token check again catches.

\* Integration contract (#5720). Manager owns one Port-admitted identity
\* and the last observed publication, independently of the Renderer lease.
\* A lease can be superseded without accepting a result or freeing physical
\* credit. Manager validates results and attaches the observed last-good
\* sequence when forwarding; the Renderer does not query Manager afterward.
\* Manual retry is a request, not a frame result. A frame-only write expiry
\* identifies the exact candidate that was not written.
\*
\* Both directions are FIFO within the live transport. The frontend handles
\* the probe behind already written frames and emits Ready behind their
\* deliverable statuses. It retains presentation while retiring its wire
\* identity, so a rejected first keyframe reports no current-epoch base,
\* even if old pixels are still visible. Once a probe is written, no old
\* status or frame can reopen the gate; the matching Ready retires credit.
\* Forwarded messages have Manager-local epoch context, not a new field on
\* each wire result. True reconnect drops the old reader and writer queues.
\*
\* Ordinary controls are abstracted to one retained batch; they neither use
\* frame credit nor participate in result correlation. Once written they
\* follow the surviving pipe's FIFO, even across a real Manager crash.
\* The failed process's unsent effects are canceled: no other process owns
\* those batches. An in-place reset is not an owner loss or a pipe loss.
\* The healthy path has one frame write and one result; there is no extra
\* admission handshake.
\* Liveness assumes the live pipe eventually drains, the ordered probe and
\* matching Ready can be delivered, and the bounded faults eventually stop.
\* A missing frame result is not evidence that the transport disconnected.

EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
    NIntents,                              \* Maximum number of material UI intents
    ShapeChanges,                          \* Set of intent IDs whose layout shape changes
    Window2Intents,                        \* Set of intent IDs that include window 2
    MaxFaults,                             \* Bound on non-spurious-timeout fault injections
    MaxSpuriousTimeouts,                   \* Separate bound on unprovoked ack-lease timeouts
    MaxAdaptations,                        \* Bound on one-shot resource adaptation records
    StallTicks,                            \* Pipe unwritable budget ticks before drain/recovery
    MaxGeneration,                         \* Finite state-space cap on recovery generation
    MaxSeq,                                \* Finite state-space cap on frame_seq
    MaxConnEpoch,                          \* Finite state-space cap on connection epochs
    Frontends,                             \* Non-empty subset of {"macos", "rust"}
    ConnectedModeFrontends,                \* Subset of frontends allowing surviving-pipe BEAM restart
    RendererReservesContext,               \* TRUE: restarted Renderer reserves gen/seq from Manager
    RequestsCorrelated,                    \* TRUE: BEAM checks (credit, gen, base) on request_keyframe
    CorrelateRejectedGen,                  \* TRUE: BEAM retains last_rejected_generation while retry is pending and validates exact mAppS
    KeyframeStartsEmpty,                   \* TRUE: keyframe validation ignores old committed snapshot
    SlowReaderIsBackPressure,              \* TRUE: retained control waiting never kills transport
    ConnectedRehandshake,                  \* TRUE: connected BEAM restart emits ResetProbe & requires Ready
    SlotPolicy,                            \* "admit" | "drop-newest" | "read-ahead"
    AckAfterPublish,                       \* TRUE: frame_applied queued only after atomic commit
    ConnectionOwned,                       \* TRUE: fresh reconnect tears down reader, slot, writer queue
    RejectPublishesNothing,                \* TRUE: rejected/missed frame commits zero state fields
    CheckMonotonicSeq,                     \* TRUE: frontend rejects frame_seq <= last committed seq
    DeltaRefMissUsesWindowRefMiss,         \* TRUE: delta missing window ref emits window_ref_miss
    BEAMTargetsWindowRefMiss,              \* TRUE: BEAM recovers active-window ref miss via same-gen replacement
    ResourcePolicyUsesTerminalDisposition, \* TRUE: resource_policy uses terminal/adapted disposition (never retryable)
    BEAMHaltsTerminalRejection,            \* TRUE: BEAM stops retrying terminally rejected intent
    AdaptedIsIntentScoped,                 \* TRUE: adapted variant never carries across SubmitIntent boundaries
    AllowEqualSeqRepublish,                \* FALSE: frontend rejects equal (g, s) frame republication
    DrainPreservesControl                  \* TRUE: PipeDrains preserves mCtl until ManagerWriteControl writes it

VARIABLES
    frontend,
    connEpochCounter,
    mConnEpoch,
    fConnEpoch,
    latestIid,
    rGen,
    rBase,
    rBaseIid,
    rNextSeq,
    rNeedKf,
    rCredit,        \* Logical lease, including unwritten candidates
    rLease,
    rTerminal,
    rAdapt,
    rHydrateWins,
    rPendingVariant,
    rRejG,          \* Failed generation retained for correlated manual retry
    mReady,
    mPendingProbe,   \* None, unsent restart/due probe, or written probe awaiting Ready
    mMinAckGen,      \* Renderer reservation floor, not an inbound status filter
    mAdmG,
    mAdmS,
    mAppG,          \* Last observed publication identity in the active epoch
    mAppS,
    mRejG,          \* Non-terminal rejected generation retained until ack, terminal, ref_miss, or ready reset
    mCur,           \* Newest unwritten candidate
    mFlight,        \* Sole exact Port-admitted frame; cleared by its result or a fence
    mCtl,
    mCtlWritten,
    pipeOpen,
    stallTime,
    toF,
    fToM,
    mToR,
    slotOwner,
    cHeld,
    cSlot,
    cPendingAck,
    cOut,
    fHas,           \* Whether the retained presentation has a usable wire identity
    fGen,
    fSeq,
    fIid,           \* Displayed intent; survives an ordered reset
    fShape,
    fWindows,
    fResync,
    fFailedGen,
    faults,
    spuriousTimeouts,
    adaptations,
    lifetime,
    timer,
    expiry,
    lost,
    ctlRetired,
    pFork,          \* macOS reader's fork of the session's Settled state (#5804)
    pForkTok,       \* Whose token the fork holds: "session", "prepared" (the in-flight step's result) or "other"
    cPrep,          \* The step the reader prepared for the item in cHeld or cSlot, or NoPrep
    pRetiring       \* An item a replaced connection's reader had read but not yet prepared, or NoItem

aux == <<lifetime, timer, expiry, lost, ctlRetired>>

prepVars == <<pFork, pForkTok, cPrep, pRetiring>>

vars == <<
    frontend, connEpochCounter, mConnEpoch, fConnEpoch,
    latestIid, rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit,
    rLease, rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
    mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
    mCur, mFlight, mCtl, mCtlWritten, pipeOpen, stallTime,
    toF, fToM, mToR,
    slotOwner, cHeld, cSlot, cPendingAck, cOut,
    fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
    faults, spuriousTimeouts, adaptations, aux, prepVars
>>

rendererVars == <<
    rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit,
    rLease, rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG
>>

frontendStateVars == <<
    fHas, fGen, fSeq, fIid, fShape, fWindows
>>

readyVars == <<mReady, mPendingProbe, mAdmG, mAdmS, mAppG, mAppS, mRejG, mFlight>>

-----------------------------------------------------------------------------
(* Domain Values & Helpers                                                 *)
-----------------------------------------------------------------------------

Windows == {1, 2}

WindowSets == {{}, {1}, {2}, {1, 2}}

NoFrame == [kind |-> "none"]
NoItem == [kind |-> "none"]
NoStatus == [kind |-> "none"]
NoAdapt == [kind |-> "none"]
NoTerminal == [kind |-> "none"]
NoPrep == [kind |-> "none"]

Max2(a, b) == IF a >= b THEN a ELSE b

\* Config overrides only. The broad historical slices need no extra fault
\* branching; the credit slice and simulation enable the injected traffic.
ExploreRecovery == FALSE
ExploreRejectedRetry == FALSE
ExerciseRecovery == TRUE
RecoveryFault == "none"
RangeAckFault == "range-ack"
WriteThroughFault == "write-through"
MissingResetFault == "no-reset"
StaleReadyFault == "stale-ready"
EarlierProbeReadyFault == "earlier-probe-ready"
LateStatusFault == "late-status"
WrongRejectionBaseFault == "rejection-base"
OldTimeoutFault == "old-timeout"
OldExpiryFault == "old-expiry"
OldBudgetFault == "old-budget"
StaleRejectedGenFault == "stale-rejected-gen"

\* macOS prepare and install (#5804), on by default. A config removes one with "<name> <- Removed".
PrepareOnReader == TRUE           \* the reader settles each item on a fork and the main thread installs it
InstallChecksBase == TRUE         \* install only a step whose base token is the session's (MingaCore::install)
ResyncFencesPreparation == TRUE   \* a preparation that started before a resync cannot overwrite the resynced fork
Removed == FALSE

ASSUME (PrepareOnReader /\ "macos" \in Frontends) => SlotPolicy = "admit"

\* The macOS frontend settles on the reader thread and installs on the main thread (#5804).
Prepares == PrepareOnReader /\ frontend = "macos"

IntentShape(i) ==
    IF i = 0 THEN 0
    ELSE IF i \in ShapeChanges THEN 1 ELSE 0

IntentWindows(i) ==
    IF i = 0 THEN {}
    ELSE IF i \in Window2Intents THEN {1, 2} ELSE {1}

MakeFrame(ce, g, s, b, iid, variant, hw, kf) ==
    [kind        |-> "frame",
     connEpoch   |-> ce,
     g           |-> g,
     s           |-> s,
     b           |-> b,
     iid         |-> iid,
     variant     |-> variant,
     shape       |-> IntentShape(iid),
     windows     |-> IntentWindows(iid),
     hydrateWins |-> hw,
     kf          |-> kf]

MakeTerminal(iid, variant) ==
    [kind |-> "terminal", iid |-> iid, variant |-> variant]

MakeProbe(ep) ==
    [kind |-> "probe", epoch |-> ep]

MakeControl(serial) ==
    [kind |-> "control", serial |-> serial]

ReadyMsg(ep) ==
    [kind |-> "ready", epoch |-> ep]

AppliedMsg(g, s) ==
    [kind |-> "applied", g |-> g, s |-> s]

RejectedMsg(g, s, base, reason, disp) ==
    [kind |-> "rejected", g |-> g, s |-> s, base |-> base, reason |-> reason, disp |-> disp]

RefMissMsg(g, s, base, wid) ==
    [kind |-> "ref_miss", g |-> g, s |-> s, base |-> base, wid |-> wid]

ReqKfMsg(g, base) ==
    [kind |-> "req_kf", g |-> g, base |-> base]

ExpiryMsg(kind, f) ==
    [kind |-> kind, epoch |-> f.connEpoch, g |-> f.g, s |-> f.s]

IsFrame(x) ==
    /\ x.kind = "frame"
    /\ x.connEpoch \in 1..MaxConnEpoch
    /\ x.g \in 1..MaxGeneration
    /\ x.s \in 1..MaxSeq
    /\ x.b \in 0..MaxSeq
    /\ x.iid \in 1..NIntents
    /\ x.variant \in {"full", "adapted"}
    /\ x.shape \in {0, 1}
    /\ x.windows \in WindowSets
    /\ x.hydrateWins \in WindowSets
    /\ x.kf \in BOOLEAN

IsTerminal(t) ==
    /\ t.kind = "terminal"
    /\ t.iid \in 1..NIntents
    /\ t.variant \in {"full", "adapted"}

IsItem(x) ==
    \/ IsFrame(x)
    \/ /\ x.kind = "probe"
       /\ x.epoch \in 1..MaxConnEpoch
    \/ /\ x.kind = "control"
       /\ x.serial \in 1..MaxFaults

IsStatus(m) ==
    \/ /\ m.kind = "ready"
       /\ m.epoch \in 1..MaxConnEpoch
    \/ /\ m.kind = "applied"
       /\ m.g \in 1..MaxGeneration
       /\ m.s \in 1..MaxSeq
    \/ /\ m.kind = "rejected"
       /\ m.g \in 1..MaxGeneration
       /\ m.s \in 1..MaxSeq
       /\ m.base \in 0..MaxSeq
       /\ m.reason \in {"non_increasing_frame_seq", "base_sequence_mismatch", "missing_window_reference", "decode_failure", "resource_policy"}
       /\ m.disp \in {"retryable", "adapted", "terminal"}
    \/ /\ m.kind = "ref_miss"
       /\ m.g \in 1..MaxGeneration
       /\ m.s \in 1..MaxSeq
       /\ m.base \in 0..MaxSeq
       /\ m.wid \in Windows
    \/ /\ m.kind = "req_kf"
       /\ m.g \in 0..MaxGeneration
       /\ m.base \in 0..MaxSeq

IsExpiry(m) ==
    /\ m.kind \in {"recover_frame", "write_budget"}
    /\ m.epoch \in 1..MaxConnEpoch
    /\ m.g \in 1..MaxGeneration
    /\ m.s \in 1..MaxSeq

IsAdapt(a) ==
    /\ a.kind = "adapt"
    /\ a.g \in 1..MaxGeneration
    /\ a.s \in 1..MaxSeq
    /\ a.iid \in 1..NIntents

\* The state settling a delivery reads and changes: the shared core's Settled on macOS (rust/minga-macos-core/src/state.rs), the Model on GTK. Swift's resync overlay (fResync, fFailedGen) is not part of it; Swift sets it from the settlement's status.
SettledState ==
    [ce |-> fConnEpoch, has |-> fHas, g |-> fGen, s |-> fSeq,
     iid |-> fIid, shape |-> fShape, wins |-> fWindows]

InitialSettled(ep) ==
    [ce |-> ep, has |-> FALSE, g |-> 0, s |-> 0, iid |-> 0, shape |-> 0, wins |-> {}]

IsSettled(st) ==
    /\ st.ce \in 1..MaxConnEpoch
    /\ st.has \in BOOLEAN
    /\ st.g \in 0..MaxGeneration
    /\ st.s \in 0..MaxSeq
    /\ st.iid \in 0..NIntents
    /\ st.shape \in {0, 1}
    /\ st.wins \in WindowSets

FaultKinds ==
    {"none", "decode_fail", "kf_ref_miss", "ref_miss_1", "ref_miss_2",
     "resource_policy_terminal", "resource_policy_adapted"}

SeqOf(seq, Pred(_)) ==
    \A i \in 1..Len(seq) : Pred(seq[i])

FrameInSeq(seq, f) ==
    \E i \in 1..Len(seq) : seq[i] = f

StatusForFrame(m, g, s) ==
    /\ m.kind \in {"applied", "rejected", "ref_miss"}
    /\ m.g = g
    /\ m.s = s

StatusForFrameInSeq(seq, g, s) ==
    \E i \in 1..Len(seq) : StatusForFrame(seq[i], g, s)

ResultFor(f, msg) ==
    /\ f # NoFrame
    /\ msg.kind \in {"applied", "rejected", "ref_miss"}
    /\ msg.g = f.g
    /\ msg.s = f.s

ValidResult(f, msg) ==
    /\ ResultFor(f, msg)
    /\ CASE msg.kind = "applied" -> TRUE
         [] msg.kind = "rejected" -> msg.base = mAppS
         [] msg.kind = "ref_miss" -> f.b > 0 /\ msg.base = f.b /\ msg.base = mAppS

RangeAck(msg) ==
    /\ msg.kind = "applied"
    /\ msg.g >= mMinAckGen
    /\ msg.g <= mAdmG
    /\ (msg.g = mAdmG => msg.s <= mAdmS)
    /\ msg.g >= mAppG
    /\ (msg.g = mAppG => msg.s > mAppS)

WithPublication(msg) == msg @@ [epoch |-> mConnEpoch, retained |-> mAppS]

RendererMatchesLease(msg) ==
    /\ rCredit = "awaiting"
    /\ msg.epoch = rLease.connEpoch
    /\ msg.g = rGen
    /\ msg.s = rLease.s

RendererMatchesRejection(msg) ==
    /\ RendererMatchesLease(msg)
    /\ msg.base = msg.retained

RendererMatchesRefMiss(msg) ==
    /\ RendererMatchesLease(msg)
    /\ rBase > 0
    /\ msg.base = rBase
    /\ msg.base = rLease.b
    /\ msg.base = msg.retained

RendererMatchesReqKf(msg) ==
    /\ rCredit = "awaiting"
    /\ rGen > 0
    /\ rTerminal = NoTerminal
    /\ msg.epoch = rLease.connEpoch
    /\ msg.base = msg.retained
    /\ msg.base >= rBase
    /\ msg.base < rLease.s
    /\ \/ msg.g = rGen
       \/ /\ CorrelateRejectedGen
          /\ rRejG > 0
          /\ msg.g = rRejG

IsStaleForRenderer(msg) ==
    CASE msg.kind = "applied" ->
            ~RendererMatchesLease(msg)
      [] msg.kind = "rejected" ->
            ~RendererMatchesRejection(msg)
      [] msg.kind = "ref_miss" ->
            ~RendererMatchesRefMiss(msg)
      [] msg.kind = "req_kf" ->
            ~RendererMatchesReqKf(msg)
      [] OTHER -> TRUE

ResultInTransit(f) ==
    \/ FrameInSeq(toF, f)
    \/ cHeld = f
    \/ cSlot = f
    \/ ResultFor(f, cPendingAck)
    \/ StatusForFrameInSeq(cOut, f.g, f.s)
    \/ StatusForFrameInSeq(fToM, f.g, f.s)

TypeOK ==
    /\ frontend \in Frontends
    /\ connEpochCounter \in 1..MaxConnEpoch
    /\ mConnEpoch \in 1..MaxConnEpoch
    /\ fConnEpoch \in 1..MaxConnEpoch
    /\ latestIid \in 0..NIntents
    /\ rGen \in 0..MaxGeneration
    /\ rBase \in 0..MaxSeq
    /\ rBaseIid \in 0..NIntents
    /\ rNextSeq \in 0..MaxSeq
    /\ rNeedKf \in BOOLEAN
    /\ rCredit \in {"idle", "awaiting"}
    /\ (rLease = NoFrame \/ IsFrame(rLease))
    /\ (rTerminal = NoTerminal \/ IsTerminal(rTerminal))
    /\ (rAdapt = NoAdapt \/ IsAdapt(rAdapt))
    /\ rHydrateWins \in WindowSets
    /\ rPendingVariant \in {"full", "adapted"}
    /\ rRejG \in 0..MaxGeneration
    /\ mReady \in BOOLEAN
    /\ mPendingProbe \in {"none", "restart", "due", "sent"}
    /\ mMinAckGen \in 0..MaxGeneration
    /\ mAdmG \in 0..MaxGeneration
    /\ mAdmS \in 0..MaxSeq
    /\ mAppG \in 0..MaxGeneration
    /\ mAppS \in 0..MaxSeq
    /\ mRejG \in 0..MaxGeneration
    /\ (mCur = NoFrame \/ IsFrame(mCur))
    /\ (mFlight = NoFrame \/ IsFrame(mFlight))
    /\ mCtl \in BOOLEAN
    /\ mCtlWritten \in 0..MaxFaults
    /\ pipeOpen \in BOOLEAN
    /\ stallTime \in 0..StallTicks
    /\ SeqOf(toF, IsItem)
    /\ SeqOf(fToM, IsStatus)
    /\ SeqOf(mToR, LAMBDA m: IsStatus(m) /\ m.epoch \in 1..MaxConnEpoch /\ m.retained \in 0..MaxSeq)
    /\ slotOwner \in {"free", "reader", "slot", "main"}
    /\ (cHeld = NoItem \/ IsItem(cHeld))
    /\ (cSlot = NoItem \/ IsItem(cSlot))
    /\ (cPendingAck = NoStatus \/ IsStatus(cPendingAck))
    /\ SeqOf(cOut, IsStatus)
    /\ fHas \in BOOLEAN
    /\ fGen \in 0..MaxGeneration
    /\ fSeq \in 0..MaxSeq
    /\ fIid \in 0..NIntents
    /\ fShape \in {0, 1}
    /\ fWindows \in WindowSets
    /\ fResync \in BOOLEAN
    /\ fFailedGen \in 0..MaxGeneration
    /\ faults \in 0..MaxFaults
    /\ spuriousTimeouts \in 0..MaxSpuriousTimeouts
    /\ adaptations \in 0..MaxAdaptations
    /\ lifetime \in [transport: 1..MaxConnEpoch, owner: 1..MaxConnEpoch]
    /\ (timer = NoFrame \/ IsFrame(timer))
    /\ (expiry = NoStatus \/ IsExpiry(expiry))
    /\ (lost = NoFrame \/ IsFrame(lost))
    /\ ctlRetired \in 0..mCtlWritten
    /\ IsSettled(pFork)
    /\ pForkTok \in {"session", "prepared", "other"}
    /\ \/ cPrep = NoPrep
       \/ /\ cPrep.kind = "prepared"
          /\ cPrep.cur \in BOOLEAN
          /\ cPrep.fk \in FaultKinds
          /\ IsItem(cPrep.item)
          /\ IsSettled(cPrep.from)
          /\ IsSettled(cPrep.res.st)
          /\ (cPrep.res.ack = NoStatus \/ IsStatus(cPrep.res.ack))
          /\ cPrep.res.rs \in {"set", "clear", "preserve"}
    /\ (pRetiring = NoItem \/ IsItem(pRetiring))

-----------------------------------------------------------------------------
(* Initial State                                                           *)
-----------------------------------------------------------------------------

Init ==
    /\ frontend \in Frontends
    /\ connEpochCounter = 1
    /\ mConnEpoch = 1
    /\ fConnEpoch = 1
    /\ latestIid = 0
    /\ rGen = 0
    /\ rBase = 0
    /\ rBaseIid = 0
    /\ rNextSeq = 0
    /\ rNeedKf = FALSE
    /\ rCredit = "idle"
    /\ rLease = NoFrame
    /\ rTerminal = NoTerminal
    /\ rAdapt = NoAdapt
    /\ rHydrateWins = {}
    /\ rPendingVariant = "full"
    /\ rRejG = 0
    /\ mReady = FALSE
    /\ mPendingProbe = "none"
    /\ mMinAckGen = 0
    /\ mAdmG = 0
    /\ mAdmS = 0
    /\ mAppG = 0
    /\ mAppS = 0
    /\ mRejG = 0
    /\ mCur = NoFrame
    /\ mFlight = NoFrame
    /\ mCtl = FALSE
    /\ mCtlWritten = 0
    /\ pipeOpen = TRUE
    /\ stallTime = StallTicks
    /\ toF = <<>>
    /\ fToM = <<>>
    /\ mToR = <<>>
    /\ slotOwner = "free"
    /\ cHeld = NoItem
    /\ cSlot = NoItem
    /\ cPendingAck = NoStatus
    /\ cOut = <<ReadyMsg(1)>>
    /\ fHas = FALSE
    /\ fGen = 0
    /\ fSeq = 0
    /\ fIid = 0
    /\ fShape = 0
    /\ fWindows = {}
    /\ fResync = FALSE
    /\ fFailedGen = 0
    /\ faults = 0
    /\ spuriousTimeouts = 0
    /\ adaptations = 0
    /\ lifetime = [transport |-> 1, owner |-> 1]
    /\ timer = NoFrame
    /\ expiry = NoStatus
    /\ lost = NoFrame
    /\ ctlRetired = 0
    /\ pFork = InitialSettled(1)
    /\ pForkTok = "session"
    /\ cPrep = NoPrep
    /\ pRetiring = NoItem

-----------------------------------------------------------------------------
(* Shared Recovery / Reset Primitives                                      *)
-----------------------------------------------------------------------------

ReserveAndClearRenderer(newGen, newSeq, pendingVariant) ==
    /\ rGen' = newGen
    /\ rNextSeq' = newSeq
    /\ rBase' = 0
    /\ rBaseIid' = 0
    /\ rNeedKf' = (latestIid > 0 \/ pendingVariant = "adapted")
    /\ rCredit' = "idle"
    /\ rLease' = NoFrame
    /\ rHydrateWins' = {}
    /\ rPendingVariant' = pendingVariant
    /\ rAdapt' = NoAdapt

ScheduleRetryKeyframe(pendingVariant) ==
    /\ rGen < MaxGeneration
    /\ LET floorGen == Max2(rGen, Max2(mMinAckGen, Max2(mAdmG, mAppG)))
           nextGen == floorGen + 1
           nextSeq == Max2(rNextSeq, Max2(mAdmS, mAppS) + 1)
       IN /\ nextGen <= MaxGeneration
          /\ nextSeq <= MaxSeq
          /\ ReserveAndClearRenderer(nextGen, nextSeq, pendingVariant)
          /\ mMinAckGen' = nextGen
          /\ mCur' = NoFrame
          /\ UNCHANGED mFlight

HaltRendererTerminal ==
    /\ rCredit' = "idle"
    /\ rLease' = NoFrame
    /\ rTerminal' = MakeTerminal(rLease.iid, rLease.variant)
    /\ rAdapt' = NoAdapt
    /\ rPendingVariant' = "full"
    /\ rHydrateWins' = {}
    /\ rRejG' = 0
    /\ UNCHANGED <<rGen, rBase, rBaseIid, rNextSeq, rNeedKf, mMinAckGen, mCur, mFlight>>

ResetManagerCommon(newEpoch, probeEpoch) ==
    /\ mConnEpoch' = newEpoch
    /\ mReady' = FALSE
    /\ mPendingProbe' = probeEpoch
    /\ mMinAckGen' = 0
    /\ mAdmG' = 0
    /\ mAdmS' = 0
    /\ mAppG' = 0
    /\ mAppS' = 0
    /\ mRejG' = 0
    /\ mCur' = NoFrame
    /\ mFlight' = NoFrame
    /\ mCtl' = FALSE

ResetRendererOnReconnect ==
    /\ rGen' = 0
    /\ rBase' = 0
    /\ rBaseIid' = 0
    /\ rNextSeq' = 0
    /\ rNeedKf' = FALSE
    /\ rCredit' = "idle"
    /\ rLease' = NoFrame
    /\ rTerminal' = NoTerminal
    /\ rAdapt' = NoAdapt
    /\ rHydrateWins' = {}
    /\ rPendingVariant' = "full"
    /\ rRejG' = 0

ResetFrontendState ==
    /\ fHas' = FALSE
    /\ fGen' = 0
    /\ fSeq' = 0
    /\ fIid' = 0
    /\ fShape' = 0
    /\ fWindows' = {}
    /\ fResync' = FALSE
    /\ fFailedGen' = 0

\* macOS (#5804) on a replaced connection: replace_connection gives the session a fresh Settled and token, replaceConnection resyncs the reader's fork to it, and the item in the slot goes with its connection.
\* The old reader is only told to stop. If it had read an item's body but not prepared it, it still prepares it on the shared FramePreparer after the resync (pRetiring, RetiredReaderPrepares). Without the generation fence, a preparation it had already finished can also land on the fork after the resync.
ReconnectPrep(newEp) ==
    IF Prepares
    THEN /\ cPrep' = IF ConnectionOwned \/ cPrep = NoPrep THEN NoPrep ELSE [cPrep EXCEPT !.cur = FALSE]
         /\ pRetiring' = IF ConnectionOwned /\ cHeld # NoItem /\ cPrep = NoPrep THEN cHeld ELSE pRetiring
         /\ \/ /\ pFork' = InitialSettled(newEp)
               /\ pForkTok' = "session"
            \/ /\ ~ResyncFencesPreparation
               /\ cHeld # NoItem
               /\ cPrep # NoPrep
               /\ pFork' = cPrep.res.st
               /\ pForkTok' = "other"
    ELSE UNCHANGED prepVars

-----------------------------------------------------------------------------
(* Editor / BEAM Renderer & Frontend Manager Actions                       *)
-----------------------------------------------------------------------------

SubmitIntent ==
    /\ latestIid < NIntents
    /\ latestIid' = latestIid + 1
    /\ rTerminal' = NoTerminal
    /\ rAdapt' = NoAdapt
    /\ rPendingVariant' = "full"
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease, rHydrateWins, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtl, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

RendererNeedsWork ==
    /\ (rCredit = "idle" \/ (mCur # NoFrame /\ mCur.iid < latestIid))
    /\ mReady
    /\ rGen > 0
    /\ latestIid > 0
    /\ rNextSeq <= MaxSeq
    /\ (IF rTerminal = NoTerminal THEN TRUE ELSE latestIid # rTerminal.iid)
    /\ (rNeedKf \/ rHydrateWins # {} \/ rPendingVariant = "adapted" \/ latestIid > rBaseIid)

RendererRender ==
    /\ RendererNeedsWork
    /\ LET isAdapted == rPendingVariant = "adapted"
           isKf == \/ rNeedKf
                   \/ rBase = 0
                   \/ isAdapted
                   \/ (latestIid \in ShapeChanges /\ rBaseIid # latestIid)
           b == IF isKf THEN 0 ELSE rBase
           hw == IF isKf THEN {} ELSE rHydrateWins
           f == MakeFrame(mConnEpoch, rGen, rNextSeq, b, latestIid, rPendingVariant, hw, isKf)
       IN /\ rCredit' = "awaiting"
          /\ rLease' = f
          /\ rNextSeq' = rNextSeq + 1
          /\ rPendingVariant' = "full"
          /\ rTerminal' = NoTerminal
          /\ mCur' = f
    /\ UNCHANGED mFlight
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNeedKf, rAdapt, rHydrateWins, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCtl, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

ManagerWriteProbe ==
    /\ pipeOpen
    /\ \/ mPendingProbe = "restart"
       \/ /\ mPendingProbe = "due"
          /\ RecoveryFault # "no-reset"
          /\ connEpochCounter < MaxConnEpoch
    /\ LET ep == IF mPendingProbe = "restart" THEN mConnEpoch ELSE connEpochCounter + 1
       IN /\ connEpochCounter' = ep
          /\ mConnEpoch' = ep
          /\ toF' = Append(toF, MakeProbe(ep))
    /\ mPendingProbe' = "sent"
    /\ mReady' = FALSE
    /\ mCur' = NoFrame
    /\ mToR' = <<>>
    /\ ReserveAndClearRenderer(rGen, rNextSeq,
           IF mCur # NoFrame /\ mCur.iid = latestIid THEN mCur.variant ELSE rPendingVariant)
    /\ rRejG' = 0
    /\ UNCHANGED <<frontend, fConnEpoch, latestIid, rTerminal,
                 mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG, mFlight,
                 mCtl, mCtlWritten, pipeOpen, stallTime, fToM,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

ManagerWrite(injectAck) ==
    /\ pipeOpen
    /\ mReady
    /\ (mPendingProbe = "none" \/ (RecoveryFault = "write-through" /\ mPendingProbe = "due"))
    /\ ~mCtl
    /\ mCur # NoFrame
    /\ mCur.iid = latestIid
    /\ mCur.g >= mMinAckGen
    /\ (mFlight = NoFrame \/ RecoveryFault = "write-through" \/ SlotPolicy # "admit")
    /\ toF' = Append(toF, mCur)
    /\ mFlight' = mCur
    /\ mAdmG' = Max2(mAdmG, mCur.g)
    /\ mAdmS' = IF mCur.g > mAdmG THEN mCur.s
                ELSE IF mCur.g = mAdmG THEN Max2(mAdmS, mCur.s)
                ELSE mAdmS
    /\ mCur' = NoFrame
    /\ IF injectAck
       THEN \* A skipped sequence above every previous write, not a delayed real ACK.
            /\ ExploreRecovery /\ faults < MaxFaults
            /\ mCur.kf /\ rBase = 0 /\ mAppS > 0 /\ mCur.s > mAdmS + 1
            /\ fToM' = Append(fToM, AppliedMsg(mCur.g, mCur.s - 1) @@ [injected |-> TRUE])
            /\ faults' = faults + 1
       ELSE UNCHANGED <<fToM, faults, prepVars>>
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAppG, mAppS, mRejG, mCtl, mCtlWritten,
                 pipeOpen, stallTime, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations, aux, prepVars>>

\* Waiting for mFlight is not eligible to try the Port, irrespective of
\* pipeOpen. The exact failed-write token can outlive that candidate.
FrameWriteBlocked ==
    /\ ~pipeOpen
    /\ mReady
    /\ mPendingProbe = "none"
    /\ mFlight = NoFrame
    /\ mCur # NoFrame
    /\ mCur.iid = latestIid

QueueFrameBudget ==
    /\ FrameWriteBlocked
    /\ ~mCtl
    /\ stallTime > 0
    /\ expiry = NoStatus
    /\ expiry' = ExpiryMsg("write_budget", mCur)
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rendererVars, readyVars, mMinAckGen, mCur, mCtl, mCtlWritten, pipeOpen, stallTime,
                 toF, fToM, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 frontendStateVars, fResync, fFailedGen, faults, spuriousTimeouts, adaptations,
                 lifetime, timer, lost, ctlRetired, prepVars>>

MatchesBlockedFrame ==
    /\ FrameWriteBlocked
    /\ ~mCtl
    /\ stallTime > 0
    /\ expiry.epoch = mConnEpoch
    /\ expiry.g = mCur.g
    /\ expiry.s = mCur.s

ExpireFrameWrite ==
    /\ expiry.kind = "write_budget"
    /\ IF MatchesBlockedFrame \/ (RecoveryFault = "old-budget" /\ FrameWriteBlocked /\ ~mCtl /\ stallTime > 0)
       THEN /\ stallTime' = stallTime - 1
            /\ mCur' = NoFrame
            /\ mMinAckGen' = Max2(mMinAckGen, mCur.g + 1)
            /\ expiry' = ExpiryMsg("recover_frame", mCur)
       ELSE /\ expiry' = NoStatus
            /\ UNCHANGED <<mCur, mMinAckGen, stallTime, prepVars>>
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rendererVars, readyVars, mCtl, mCtlWritten, pipeOpen, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut, frontendStateVars, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, lifetime, timer, lost, ctlRetired, prepVars>>

OutputBudgetExpires ==
    /\ ~pipeOpen
    /\ mReady
    /\ stallTime > 0
    /\ mCtl
    /\ UNCHANGED <<timer, expiry, frontend, latestIid, mCtlWritten, faults, spuriousTimeouts, adaptations>>
    /\ IF SlowReaderIsBackPressure
            THEN /\ stallTime' = stallTime - 1
                 /\ UNCHANGED <<connEpochCounter, mConnEpoch, mReady, mPendingProbe,
                                mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG, mCur, mFlight, mCtl,
                                toF, fToM, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                                rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                                rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                                fConnEpoch, fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                                pipeOpen, lifetime, lost, ctlRetired, prepVars>>
            ELSE IF stallTime = 1
            THEN \* Old #4666 / current output_unresponsive_ms transport kill
                 /\ connEpochCounter < MaxConnEpoch
                 /\ LET newEp == connEpochCounter + 1
                    IN /\ connEpochCounter' = newEp
                       /\ lifetime' = [lifetime EXCEPT !.transport = @ + 1]
                       /\ ctlRetired' = mCtlWritten
                       /\ lost' = NoFrame
                       /\ ResetManagerCommon(newEp, "none")
                       /\ ResetRendererOnReconnect
                       /\ mToR' = <<>>
                       /\ toF' = <<>>
                       /\ fToM' = <<>>
                       /\ pipeOpen' = TRUE
                       /\ stallTime' = StallTicks
                       /\ fConnEpoch' = newEp
                       /\ ResetFrontendState
                       /\ ReconnectPrep(newEp)
                       /\ IF ConnectionOwned
                          THEN /\ slotOwner' = "free"
                               /\ cHeld' = NoItem
                               /\ cSlot' = NoItem
                               /\ cPendingAck' = NoStatus
                               /\ cOut' = <<ReadyMsg(newEp)>>
                          ELSE UNCHANGED <<slotOwner, cHeld, cSlot, cPendingAck, cOut>>
            ELSE /\ stallTime' = stallTime - 1
                 /\ UNCHANGED <<connEpochCounter, mConnEpoch, mReady, mPendingProbe,
                                mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG, mCur, mFlight, mCtl,
                                toF, fToM, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                                rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                                rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                                fConnEpoch, fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                                pipeOpen, lifetime, lost, ctlRetired, prepVars>>

ManagerWriteControl ==
    /\ pipeOpen
    /\ (mReady \/ mPendingProbe = "sent")
    /\ mCtl
    /\ mCtl' = FALSE
    /\ mCtlWritten' = mCtlWritten + 1
    /\ toF' = Append(toF, MakeControl(mCtlWritten'))
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG, mCur, mFlight,
                 pipeOpen, stallTime, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

PipeDrains ==
    /\ ~pipeOpen
    /\ pipeOpen' = TRUE
    /\ stallTime' = StallTicks
    /\ mCtl' = IF DrainPreservesControl THEN mCtl ELSE FALSE
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG, mCur, mFlight,
                 mCtlWritten, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

-----------------------------------------------------------------------------
(* Frontend Decoupled Pipeline: Reader -> Slot -> Main -> Ack -> Writer    *)
-----------------------------------------------------------------------------

ClientRead ==
    /\ toF # <<>>
    /\ cHeld = NoItem
    /\ IF SlotPolicy = "admit"
       THEN /\ slotOwner = "free"
            /\ slotOwner' = "reader"
       ELSE UNCHANGED slotOwner
    /\ cHeld' = Head(toF)
    /\ toF' = Tail(toF)
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtl, mCtlWritten, pipeOpen, stallTime, fToM, mToR,
                 cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

ClientHandoff ==
    /\ cHeld # NoItem
    \* On macOS the reader hands off the packet it has prepared (InboundPacket.prepared).
    /\ (Prepares => cPrep # NoPrep)
    /\ IF SlotPolicy = "drop-newest"
       THEN IF slotOwner = "free"
            THEN /\ cSlot' = cHeld
                 /\ cHeld' = NoItem
                 /\ slotOwner' = "slot"
                 /\ cOut' = IF ~AckAfterPublish /\ cHeld.kind = "frame"
                            THEN Append(cOut, AppliedMsg(cHeld.g, cHeld.s))
                            ELSE cOut
            ELSE /\ cHeld' = NoItem
                 /\ cSlot' = cSlot
                 /\ slotOwner' = slotOwner
                 /\ cOut' = cOut
       ELSE /\ cSlot = NoItem
            /\ IF SlotPolicy = "admit"
               THEN slotOwner = "reader"
               ELSE slotOwner = "free"
            /\ cSlot' = cHeld
            /\ cHeld' = NoItem
            /\ slotOwner' = "slot"
            /\ cOut' = IF ~AckAfterPublish /\ cHeld.kind = "frame"
                       THEN Append(cOut, AppliedMsg(cHeld.g, cHeld.s))
                       ELSE cOut
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtl, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 cPendingAck,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

\* Settling one item on a Settled state: the outcome is the state it leaves, the status it queues, and what Swift does to its resync overlay ("set", "clear" or "preserve").
\* SettleOn is Settled::settle (rust/minga-macos-core/src/state.rs) on macOS and Model::handle_checked on GTK. ClientApply runs it on the session's state, and on macOS ClientPrepare runs it on the reader's fork, so both paths decide with one function, as the code does.
Outcome(st, ack, rs) == [st |-> st, ack |-> ack, rs |-> rs]

KeepOn(st) == Outcome(st, NoStatus, "preserve")

\* A rejection or a window_ref_miss reports the base it was decided on, and commits nothing (RejectPublishesNothing).
RejectedState(st, item) ==
    IF RejectPublishesNothing THEN st ELSE [st EXCEPT !.s = item.s]

RejectOn(st, item, reason, disp, rs) ==
    Outcome(RejectedState(st, item), RejectedMsg(item.g, item.s, st.s, reason, disp), rs)

RefMissOn(st, item, wid) ==
    Outcome(RejectedState(st, item), RefMissMsg(item.g, item.s, st.s, wid), "preserve")

CleanOn(st, item) ==
    Outcome([ce |-> st.ce, has |-> TRUE, g |-> item.g, s |-> item.s,
             iid |-> item.iid, shape |-> item.shape, wins |-> item.windows],
            AppliedMsg(item.g, item.s), "clear")

\* New transaction identity, same retained presentation.
ProbeOn(st, item) ==
    Outcome([st EXCEPT !.ce = item.epoch, !.has = FALSE, !.g = 0, !.s = 0],
            ReadyMsg(item.epoch), "clear")

ResourceDisp(faultKind) ==
    IF ~ResourcePolicyUsesTerminalDisposition
    THEN "retryable"
    ELSE IF faultKind = "resource_policy_adapted"
    THEN "adapted"
    ELSE "terminal"

ResourceResync ==
    IF ResourcePolicyUsesTerminalDisposition THEN "clear" ELSE "preserve"

EqualSeqAllowedOn(st, item) ==
    AllowEqualSeqRepublish /\ st.has /\ item.g = st.g /\ item.s = st.s

\* A frame from a generation older than the committed one is dropped with no status, as the shared core does (rust/minga-model/src/pure/admission.rs admit, Admission::Drop; frame.rs status returns None).
\* The ordered BEAM producer never sends one inside an epoch (IdentityMovesForward), so the must-pass configs never reach this branch; it is modeled so the model's frontend matches the code on every path.
OlderGenerationOn(st, item) ==
    CheckMonotonicSeq /\ st.has /\ item.g < st.g

SeqRejectedOn(st, item) ==
    CheckMonotonicSeq /\ st.has /\ (item.g < st.g \/ item.s <= st.s) /\ ~EqualSeqAllowedOn(st, item)

EqualSeqAllowed(item) == EqualSeqAllowedOn(SettledState, item)
OlderGeneration(item) == OlderGenerationOn(SettledState, item)
SeqRejected(item) == SeqRejectedOn(SettledState, item)

\* Settled::settle has no notion of a connection: a frame of an expired epoch is filtered before it reaches the session (DispatchOn), not by the settle itself. So settling an old connection's frame on a fork settles it like any other frame.
FrameOutcomeOn(st, item, faultKind) ==
    IF OlderGenerationOn(st, item)
    THEN \* Older generation dropped unanswered (Admission::Drop)
         KeepOn(st)
    ELSE IF SeqRejectedOn(st, item)
    THEN RejectOn(st, item, "non_increasing_frame_seq", "retryable", "set")
    ELSE IF item.kf
    THEN \* Keyframe path
         IF ~KeyframeStartsEmpty /\ st.has /\ st.shape # item.shape
         THEN RejectOn(st, item, "missing_window_reference", "retryable", "set")
         ELSE CASE faultKind = "decode_fail" ->
                RejectOn(st, item, "decode_failure", "retryable", "set")
              [] faultKind = "kf_ref_miss" ->
                RejectOn(st, item, "missing_window_reference", "retryable", "set")
              [] faultKind \in {"resource_policy_terminal", "resource_policy_adapted"} ->
                RejectOn(st, item, "resource_policy", ResourceDisp(faultKind), ResourceResync)
              [] OTHER ->
                CleanOn(st, item)
    ELSE \* Delta / targeted replacement path (frontend validates wire seq & gen only, never ghost biid)
         IF ~st.has \/ item.g # st.g \/ item.b # st.s
         THEN RejectOn(st, item, "base_sequence_mismatch", "retryable", "set")
         ELSE IF faultKind \in {"ref_miss_1", "ref_miss_2"}
         THEN LET wid == IF faultKind = "ref_miss_1" THEN 1 ELSE 2
              IN IF DeltaRefMissUsesWindowRefMiss
                 THEN RefMissOn(st, item, wid)
                 ELSE RejectOn(st, item, "missing_window_reference", "retryable", "set")
         ELSE CASE faultKind = "decode_fail" ->
                RejectOn(st, item, "decode_failure", "retryable", "set")
              [] faultKind \in {"resource_policy_terminal", "resource_policy_adapted"} ->
                RejectOn(st, item, "resource_policy", ResourceDisp(faultKind), ResourceResync)
              [] OTHER ->
                CleanOn(st, item)

SettleOn(st, item, faultKind) ==
    CASE item.kind = "probe" -> ProbeOn(st, item)
      [] item.kind = "control" -> KeepOn(st)
      [] OTHER -> FrameOutcomeOn(st, item, faultKind)

\* A frame from an expired connection epoch is dropped before it reaches the session, with no status: on macOS CommandDispatcher.dispatch(_:connectionID:) drops a packet of a retired or replaced connection, and on GTK the connection's reader, slot and main loop go with it.
DroppedAtDispatch(item) ==
    item.kind = "frame" /\ item.connEpoch # fConnEpoch

\* What the main thread's step does to the session: the dispatch filter, then the settle.
DispatchOn(st, item, faultKind) ==
    IF item.kind = "frame" /\ item.connEpoch # st.ce THEN KeepOn(st) ELSE SettleOn(st, item, faultKind)

\* The environment faults an item can carry when settled on st. A fault is chosen where the item is settled: on the session for ClientApply, on the fork for ClientPrepare.
FaultFitsOn(st, item, faultKind) ==
    \/ faultKind = "none"
    \/ /\ item.kind = "frame"
       /\ ~OlderGenerationOn(st, item)
       /\ ~SeqRejectedOn(st, item)
       /\ (faultKind = "kf_ref_miss" => item.kf)
       /\ (faultKind \in {"ref_miss_1", "ref_miss_2"} =>
             LET wid == IF faultKind = "ref_miss_1" THEN 1 ELSE 2
             IN /\ ~item.kf
                /\ st.has /\ item.g = st.g /\ item.b = st.s
                /\ wid \in item.windows)
       /\ (faultKind \in {"resource_policy_terminal", "resource_policy_adapted"} =>
             (item.kf \/ (st.has /\ item.g = st.g /\ item.b = st.s)))

FaultBudget(faultKind) ==
    IF faultKind = "none"
    THEN faults' = faults
    ELSE /\ faults < MaxFaults
         /\ faults' = faults + 1

\* The session takes an outcome: its Settled state and the status it holds until ClientAcknowledge, and Swift updates its resync overlay from the status.
TakeOutcome(r, item) ==
    /\ fConnEpoch' = r.st.ce
    /\ fHas' = r.st.has
    /\ fGen' = r.st.g
    /\ fSeq' = r.st.s
    /\ fIid' = r.st.iid
    /\ fShape' = r.st.shape
    /\ fWindows' = r.st.wins
    /\ cPendingAck' = r.ack
    /\ fResync' = CASE r.rs = "set" -> TRUE
                    [] r.rs = "clear" -> FALSE
                    [] OTHER -> fResync
    /\ fFailedGen' = CASE r.rs = "set" -> item.g
                       [] r.rs = "clear" -> 0
                       [] OTHER -> fFailedGen

\* A replaced connection's reader prepares the item it had read (ProtocolReader.readPacket calls prepare after stop). It reads the fork and generation after the resync, so the generation fence lets its result through, and the fork now holds a state the session never takes. The old connection's handoff then drops its packet.
RetiredReaderPrepares ==
    /\ Prepares
    /\ pRetiring # NoItem
    /\ pFork' = SettleOn(pFork, pRetiring, "none").st
    /\ pForkTok' = "other"
    /\ pRetiring' = NoItem
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rendererVars, readyVars, mMinAckGen, mCur, mCtl, mCtlWritten, pipeOpen, stallTime,
                 toF, fToM, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut, cPrep,
                 frontendStateVars, fResync, fFailedGen, faults, spuriousTimeouts, adaptations, aux>>

\* Reader thread, holding admission: settle the item just read on the fork, and advance the fork to the state that left.
ClientPrepare(faultKind) ==
    /\ Prepares
    /\ cHeld # NoItem
    /\ cPrep = NoPrep
    /\ FaultFitsOn(pFork, cHeld, faultKind)
    /\ FaultBudget(faultKind)
    /\ LET r == SettleOn(pFork, cHeld, faultKind)
       IN /\ cPrep' = [kind |-> "prepared", item |-> cHeld, cur |-> pForkTok = "session", from |-> pFork, fk |-> faultKind, res |-> r]
          /\ pFork' = r.st
          /\ pForkTok' = "prepared"
    /\ UNCHANGED pRetiring
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rendererVars, readyVars, mMinAckGen, mCur, mCtl, mCtlWritten, pipeOpen, stallTime,
                 toF, fToM, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 frontendStateVars, fResync, fFailedGen, spuriousTimeouts, adaptations, aux>>

\* Main thread: install the prepared step (MingaCore::install). The step's faults were counted where it was settled.
\* A packet of an expired connection is dropped at dispatch before any install: the session is untouched, and the fork keeps the result the reader prepared from it, because nothing resyncs it.
ClientInstall ==
    /\ Prepares
    /\ slotOwner = "slot"
    /\ cSlot # NoItem
    /\ cPendingAck = NoStatus
    /\ cPrep # NoPrep
    /\ IF DroppedAtDispatch(cSlot)
       THEN /\ TakeOutcome(KeepOn(SettledState), cSlot)
            /\ pForkTok' = IF pForkTok = "prepared" THEN "other" ELSE pForkTok
       ELSE /\ (InstallChecksBase => cPrep.cur)
            /\ TakeOutcome(cPrep.res, cSlot)
            /\ pForkTok' = IF pForkTok = "prepared" THEN "session" ELSE "other"
    /\ slotOwner' = "main"
    /\ cSlot' = NoItem
    /\ ctlRetired' = IF cSlot.kind = "control" THEN cSlot.serial ELSE ctlRetired
    /\ cPrep' = NoPrep
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, latestIid,
                 rendererVars, readyVars, mMinAckGen,
                 mCur, mCtl, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 cHeld, cOut, faults, spuriousTimeouts, adaptations, lifetime, timer, expiry, lost, pFork, pRetiring>>

\* Main thread: settle the item on the session's own state. On macOS after #5804 this is the fallback for a prepared step whose base is not the session's token, and it resyncs the fork to the state it leaves.
ClientApply(faultKind) ==
    /\ slotOwner = "slot"
    /\ cSlot # NoItem
    /\ cPendingAck = NoStatus
    /\ FaultFitsOn(SettledState, cSlot, faultKind)
    /\ (faultKind # "none" => ~DroppedAtDispatch(cSlot))
    /\ FaultBudget(faultKind)
    /\ LET r == DispatchOn(SettledState, cSlot, faultKind)
       IN /\ TakeOutcome(r, cSlot)
          /\ IF Prepares
             THEN /\ cPrep # NoPrep
                  /\ ~DroppedAtDispatch(cSlot)
                  /\ InstallChecksBase
                  /\ ~cPrep.cur
                  /\ pFork' = r.st
                  /\ pForkTok' = "session"
                  /\ cPrep' = NoPrep
                  /\ UNCHANGED pRetiring
             ELSE UNCHANGED prepVars
    /\ slotOwner' = "main"
    /\ cSlot' = NoItem
    /\ ctlRetired' = IF cSlot.kind = "control" THEN cSlot.serial ELSE ctlRetired
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtl, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 cHeld, cOut, spuriousTimeouts, adaptations, lifetime, timer, expiry, lost>>

ClientAcknowledge(dropResult) ==
    /\ slotOwner = "main"
    /\ slotOwner' = "free"
    /\ IF dropResult
       THEN /\ ExploreRecovery /\ faults < MaxFaults
            /\ ResultFor(mFlight, cPendingAck)
            /\ lost' = mFlight
            /\ cOut' = cOut
            /\ faults' = faults + 1
       ELSE /\ UNCHANGED <<faults, lost, prepVars>>
            /\ cOut' = IF cPendingAck = NoStatus \/ (cPendingAck.kind = "applied" /\ ~AckAfterPublish)
                       THEN cOut ELSE Append(cOut, cPendingAck)
    /\ cPendingAck' = NoStatus
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtl, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 cHeld, cSlot,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations, lifetime, timer, expiry, ctlRetired, prepVars>>

ClientWrite ==
    /\ cOut # <<>>
    /\ fToM' = Append(fToM, Head(cOut))
    /\ cOut' = Tail(cOut)
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtl, mCtlWritten, pipeOpen, stallTime, toF, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

-----------------------------------------------------------------------------
(* BEAM Manager & Renderer Receive Actions                                 *)
-----------------------------------------------------------------------------

CanAcceptReady(msg) ==
    /\ ~mReady
    /\ mPendingProbe # "restart"
    /\ msg.epoch = mConnEpoch

ReceiveReady(msg) ==
    IF \/ CanAcceptReady(msg)
       \/ (RecoveryFault = "stale-ready" /\ mPendingProbe = "sent")
       \/ (RecoveryFault = "earlier-probe-ready" /\ mPendingProbe = "sent"
           /\ lifetime.owner >= 3 /\ msg.epoch > 1 /\ msg.epoch < mConnEpoch)
    THEN /\ mReady' = TRUE
         /\ mPendingProbe' = "none"
         /\ mFlight' = NoFrame
         /\ mAdmG' = 0
         /\ mAdmS' = 0
         /\ mAppG' = 0
         /\ mAppS' = 0
         /\ mRejG' = 0
         /\ rGen' = Max2(rGen, 1)
         /\ rNextSeq' = Max2(rNextSeq, 1)
         /\ rNeedKf' = (latestIid > 0)
         /\ UNCHANGED <<mToR, rBase, rBaseIid, rCredit, rLease, rTerminal,
                        rAdapt, rHydrateWins, rPendingVariant, rRejG, prepVars>>
    ELSE UNCHANGED <<readyVars, mToR, rendererVars, prepVars>>

ReceiveStatus(msg) ==
    IF ~mReady /\ RecoveryFault # "late-status"
    THEN UNCHANGED <<readyVars, mToR, prepVars>>
    ELSE IF ValidResult(mFlight, msg)
         THEN /\ mFlight' = NoFrame
              /\ mPendingProbe' = IF mPendingProbe = "due" THEN "none" ELSE mPendingProbe
              /\ mAppG' = IF msg.kind = "applied" THEN msg.g ELSE mAppG
              /\ mAppS' = IF msg.kind = "applied" THEN msg.s ELSE mAppS
              /\ mRejG' = IF msg.kind = "rejected"
                          THEN IF msg.disp # "terminal" THEN msg.g ELSE 0
                          ELSE IF msg.kind = "applied" /\ RecoveryFault = StaleRejectedGenFault
                          THEN mRejG
                          ELSE 0
              /\ mToR' = Append(mToR, WithPublication(msg))
              /\ UNCHANGED <<mReady, mAdmG, mAdmS, prepVars>>
         ELSE IF RecoveryFault = "range-ack" /\ RangeAck(msg)
                 /\ Len(fToM) > 1 /\ fToM[2].kind = "rejected"
                 /\ fToM[2].disp = "terminal" /\ ValidResult(mFlight, fToM[2])
              THEN /\ mAppG' = msg.g
                   /\ mAppS' = msg.s
                   /\ UNCHANGED <<mReady, mPendingProbe, mAdmG, mAdmS, mRejG, mFlight, mToR, prepVars>>
              ELSE IF msg.kind = "req_kf" /\ ~RequestsCorrelated
                   THEN /\ mToR' = Append(mToR, WithPublication(msg))
                        /\ UNCHANGED readyVars
              ELSE IF msg.kind = "req_kf" /\ mFlight # NoFrame /\ msg.g = mFlight.g /\ msg.base = mAppS
                   THEN /\ mToR' = Append(mToR, WithPublication(msg))
                        /\ UNCHANGED readyVars
              ELSE IF msg.kind = "req_kf" /\ CorrelateRejectedGen /\ mRejG > 0 /\ msg.g = mRejG /\ msg.base = mAppS
                   THEN /\ mToR' = Append(mToR, WithPublication(msg))
                        /\ UNCHANGED readyVars
              ELSE UNCHANGED <<readyVars, mToR, prepVars>>

ManagerReceive ==
    /\ fToM # <<>>
    /\ LET msg == Head(fToM)
       IN /\ fToM' = Tail(fToM)
          /\ IF msg.kind = "ready"
             THEN ReceiveReady(msg)
             ELSE /\ ReceiveStatus(msg)
                  /\ UNCHANGED rendererVars
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 mMinAckGen, mCur, mCtl, mCtlWritten, pipeOpen, stallTime,
                 toF, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

SameIntentRetryVariant ==
    IF rLease = NoFrame
    THEN rPendingVariant
    ELSE IF ~AdaptedIsIntentScoped \/ rLease.iid = latestIid
         THEN rLease.variant
         ELSE "full"

HandleRejection(msg) ==
    IF ~RendererMatchesRejection(msg) \/ (RecoveryFault = "rejection-base" /\ msg.base # rLease.b)
    THEN UNCHANGED <<rendererVars, mMinAckGen, mCur, mFlight, prepVars>>
    ELSE IF msg.disp = "terminal"
    THEN IF BEAMHaltsTerminalRejection
         THEN HaltRendererTerminal
         ELSE /\ ScheduleRetryKeyframe("full")
              /\ rTerminal' = rTerminal
              /\ rRejG' = 0
    ELSE IF msg.disp = "adapted"
    THEN IF rAdapt # NoAdapt /\ rAdapt.g = msg.g /\ rAdapt.s = msg.s
            /\ rAdapt.iid = latestIid /\ rLease.iid = latestIid
            /\ rLease.variant = "full" /\ BEAMHaltsTerminalRejection
         THEN \* Consume one-shot adaptation evidence and emit one fresh adapted keyframe
              /\ ScheduleRetryKeyframe("adapted")
              /\ rTerminal' = NoTerminal
              /\ rRejG' = msg.g
         ELSE IF BEAMHaltsTerminalRejection
         THEN HaltRendererTerminal
         ELSE /\ ScheduleRetryKeyframe(SameIntentRetryVariant)
              /\ rTerminal' = rTerminal
              /\ rRejG' = msg.g
    ELSE \* msg.disp = "retryable"
         IF msg.reason = "resource_policy" /\ BEAMHaltsTerminalRejection
         THEN HaltRendererTerminal
         ELSE /\ ScheduleRetryKeyframe(SameIntentRetryVariant)
              /\ rTerminal' = rTerminal
              /\ rRejG' = msg.g

HandleRefMiss(msg) ==
    IF ~RendererMatchesRefMiss(msg)
    THEN UNCHANGED <<rendererVars, mMinAckGen, mCur, mFlight, prepVars>>
    ELSE IF msg.wid \in IntentWindows(latestIid) /\ ~rNeedKf /\ rBase > 0 /\ BEAMTargetsWindowRefMiss
    THEN \* Targeted same-generation replacement
         /\ rCredit' = "idle"
         /\ rLease' = NoFrame
         /\ rAdapt' = NoAdapt
         /\ rHydrateWins' = rHydrateWins \cup {msg.wid}
         /\ rRejG' = 0
         /\ UNCHANGED <<rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rTerminal, rPendingVariant,
                        mMinAckGen, mCur, mFlight, prepVars>>
    ELSE \* Window retired, keyframe needed, or targeted replacement disabled -> fall back to keyframe
         /\ ScheduleRetryKeyframe(SameIntentRetryVariant)
         /\ rTerminal' = rTerminal
         /\ rRejG' = 0

HandleRequestKf(msg) ==
    LET matches == IF RequestsCorrelated
                   THEN RendererMatchesReqKf(msg)
                   ELSE TRUE
    IN IF matches
       THEN /\ ScheduleRetryKeyframe(SameIntentRetryVariant)
            /\ rTerminal' = rTerminal
            /\ UNCHANGED rRejG
       ELSE UNCHANGED <<rendererVars, mMinAckGen, mCur, mFlight, prepVars>>

RendererReceive ==
    /\ mToR # <<>>
    /\ LET msg == Head(mToR)
       IN /\ mToR' = Tail(mToR)
          /\ lost' = IF lost # NoFrame /\ msg.kind = "applied" /\ RendererMatchesLease(msg)
                        /\ rLease.kf /\ rLease.connEpoch > lost.connEpoch
                     THEN NoFrame ELSE lost
          /\ CASE msg.kind = "applied" ->
                IF RendererMatchesLease(msg)
                THEN /\ rCredit' = "idle"
                     /\ rBase' = rLease.s
                     /\ rBaseIid' = rLease.iid
                     /\ rNeedKf' = FALSE
                     /\ rHydrateWins' = {}
                     /\ rAdapt' = NoAdapt
                     /\ rLease' = NoFrame
                     /\ rRejG' = 0
                     /\ UNCHANGED <<rGen, rNextSeq, rTerminal, rPendingVariant,
                                    mMinAckGen, mCur, mFlight, prepVars>>
                ELSE UNCHANGED <<rendererVars, mMinAckGen, mCur, mFlight, prepVars>>
             [] msg.kind = "rejected" ->
                HandleRejection(msg)
             [] msg.kind = "ref_miss" ->
                HandleRefMiss(msg)
             [] msg.kind = "req_kf" ->
                HandleRequestKf(msg)
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 mReady, mAdmG, mAdmS, mAppG, mAppS, mRejG, mPendingProbe, mCtl,
                 mCtlWritten, pipeOpen, stallTime, toF, fToM,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, lifetime, timer, expiry, ctlRetired, prepVars>>

RendererReceiveExpiry ==
    /\ expiry.kind = "recover_frame"
    /\ expiry' = NoStatus
    /\ IF RendererMatchesLease(expiry) \/ (RecoveryFault = "old-expiry" /\ rLease # NoFrame)
       THEN /\ ScheduleRetryKeyframe(SameIntentRetryVariant)
            /\ rTerminal' = rTerminal
            /\ UNCHANGED rRejG
       ELSE UNCHANGED <<rendererVars, mMinAckGen, mCur, mFlight, prepVars>>
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid, readyVars,
                 mCtl, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut, frontendStateVars, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, lifetime, timer, lost, ctlRetired, prepVars>>

-----------------------------------------------------------------------------
(* Timeouts, Adaptation Evidence & Environment Faults                      *)
-----------------------------------------------------------------------------

\* Only actual ManagerWrite makes a result deadline eligible. The justified
\* branch is weakly fair once there is no deliverable result; the bounded
\* spurious branch explores expiry while a valid result is still in transit.
QueueTimeout(kind) ==
    /\ timer = NoFrame
    /\ mFlight # NoFrame
    /\ mReady
    /\ mPendingProbe = "none"
    /\ timer' = mFlight
    /\ IF kind = "justified"
       THEN /\ ~ResultInTransit(mFlight)
            /\ spuriousTimeouts' = spuriousTimeouts
       ELSE /\ kind = "spurious"
            /\ spuriousTimeouts < MaxSpuriousTimeouts
            /\ spuriousTimeouts' = spuriousTimeouts + 1
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rendererVars, readyVars, mMinAckGen, mCur, mCtl, mCtlWritten, pipeOpen, stallTime,
                 toF, fToM, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 frontendStateVars, fResync, fFailedGen, faults, adaptations, lifetime, expiry, lost, ctlRetired, prepVars>>

Timeout ==
    /\ timer # NoFrame
    /\ timer' = NoFrame
    /\ IF mReady /\ mPendingProbe = "none"
          /\ (timer = mFlight \/ (RecoveryFault = "old-timeout" /\ mFlight # NoFrame))
       THEN /\ mPendingProbe' = "due"
            /\ IF mFlight = rLease
               THEN /\ ScheduleRetryKeyframe(SameIntentRetryVariant)
                    /\ rTerminal' = rTerminal
                    /\ UNCHANGED rRejG
               ELSE UNCHANGED <<rendererVars, mMinAckGen, mCur, mFlight, prepVars>>
       ELSE UNCHANGED <<rendererVars, mMinAckGen, mCur, mFlight, mPendingProbe, prepVars>>
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 mReady, mAdmG, mAdmS, mAppG, mAppS, mRejG, mCtl, mCtlWritten, pipeOpen, stallTime,
                 toF, fToM, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 frontendStateVars, fResync, fFailedGen, faults, spuriousTimeouts, adaptations,
                 lifetime, expiry, lost, ctlRetired, prepVars>>

RecordAdaptation ==
    /\ adaptations < MaxAdaptations
    /\ faults < MaxFaults
    /\ rCredit = "awaiting"
    /\ rLease.iid = latestIid
    /\ rLease.variant = "full"
    /\ rAdapt = NoAdapt
    /\ rAdapt' = [kind |-> "adapt", g |-> rGen, s |-> rLease.s, iid |-> rLease.iid]
    /\ adaptations' = adaptations + 1
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtl, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, aux, prepVars>>

InjectStaleReady ==
    /\ ExploreRecovery
    /\ mPendingProbe = "sent"
    /\ faults < MaxFaults
    /\ fToM' = Append(fToM, ReadyMsg(mConnEpoch - 1))
    /\ faults' = faults + 1
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rendererVars, readyVars, mMinAckGen, mCur, mCtl, mCtlWritten, pipeOpen, stallTime,
                 toF, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 frontendStateVars, fResync, fFailedGen, spuriousTimeouts, adaptations, aux, prepVars>>

FrontendManualRetry ==
    /\ faults < MaxFaults
    /\ fResync
    /\ cOut' = Append(cOut, ReqKfMsg(IF fFailedGen > 0 THEN fFailedGen ELSE fGen, fSeq))
    /\ faults' = faults + 1
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtl, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations, aux, prepVars>>

InjectStaleReqKf ==
    /\ ExploreRejectedRetry
    /\ mReady
    /\ faults < MaxFaults
    /\ \E g \in ({1, rGen} \ {0}),
          b \in (IF mAppS > 0 THEN {mAppS - 1, mAppS} ELSE {0}) :
          fToM' = Append(fToM, ReqKfMsg(g, b))
    /\ faults' = faults + 1
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rendererVars, readyVars, mMinAckGen, mCur, mCtl, mCtlWritten, pipeOpen, stallTime,
                 toF, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 frontendStateVars, fResync, fFailedGen, spuriousTimeouts, adaptations, aux, prepVars>>

PipeStalls ==
    /\ faults < MaxFaults
    /\ pipeOpen
    /\ mReady
    /\ pipeOpen' = FALSE
    /\ stallTime' = StallTicks
    /\ faults' = faults + 1
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtl, mCtlWritten, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations, aux, prepVars>>

EmitControl ==
    /\ ~pipeOpen
    /\ mReady
    /\ ~mCtl
    /\ stallTime > 0
    /\ mCtl' = TRUE
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rPendingVariant, rRejG,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mRejG,
                 mCur, mFlight, mCtlWritten, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations, aux, prepVars>>

RendererCrash ==
    /\ faults < MaxFaults
    /\ (mReady \/ mPendingProbe = "sent")
    /\ mAdmG < MaxGeneration
    /\ mAdmS < MaxSeq
    /\ faults' = faults + 1
    /\ IF RendererReservesContext
       THEN LET floorGen == Max2(mMinAckGen, Max2(mAdmG, mAppG))
                nextGen == floorGen + 1
                nextSeq == Max2(mAdmS, mAppS) + 1
            IN /\ nextGen < MaxGeneration
               /\ nextSeq <= MaxSeq
               /\ ReserveAndClearRenderer(nextGen, nextSeq, "full")
               /\ mMinAckGen' = nextGen
               /\ mCur' = NoFrame
               /\ UNCHANGED mFlight
       ELSE /\ ReserveAndClearRenderer(1, 1, "full")
            /\ UNCHANGED <<mMinAckGen, mCur, mFlight, prepVars>>
    /\ rRejG' = 0
    /\ mToR' = <<>>
    /\ rTerminal' = NoTerminal
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 mReady, mPendingProbe, mAdmG, mAdmS, mAppG, mAppS, mRejG, mCtl,
                 mCtlWritten, pipeOpen, stallTime, toF, fToM,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations, aux, prepVars>>

TransportReconnect ==
    /\ faults < MaxFaults
    /\ connEpochCounter < MaxConnEpoch
    /\ faults' = faults + 1
    /\ LET newEp == connEpochCounter + 1
       IN /\ connEpochCounter' = newEp
          /\ lifetime' = [lifetime EXCEPT !.transport = @ + 1]
          /\ ctlRetired' = mCtlWritten
          /\ lost' = NoFrame
          /\ ResetManagerCommon(newEp, "none")
          /\ ResetRendererOnReconnect
          /\ mToR' = <<>>
          /\ toF' = <<>>
          /\ pipeOpen' = TRUE
          /\ stallTime' = StallTicks
          /\ ResetFrontendState
          /\ fConnEpoch' = newEp
          /\ IF ConnectionOwned
             THEN /\ fToM' = <<>>
                  /\ slotOwner' = "free"
                  /\ cHeld' = NoItem
                  /\ cSlot' = NoItem
                  /\ cPendingAck' = NoStatus
                  /\ cOut' = <<ReadyMsg(newEp)>>
             ELSE \* Broken shared-ownership: reader, slot, and writer queue outlive connection
                  /\ fToM' = <<ReadyMsg(newEp)>>
                  /\ UNCHANGED <<slotOwner, cHeld, cSlot, cPendingAck, cOut>>
          /\ ReconnectPrep(newEp)
    /\ UNCHANGED <<frontend, latestIid, mCtlWritten, spuriousTimeouts, adaptations, timer, expiry>>

ConnectedManagerRestart ==
    /\ frontend \in ConnectedModeFrontends
    /\ faults < MaxFaults
    \* The crashed owner can leave a probe already written to the old pipe.
    \* Its Ready is not authority to open the replacement Manager's gate.
    /\ connEpochCounter < MaxConnEpoch
    /\ faults' = faults + 1
    /\ LET newEp == connEpochCounter + 1
           probe == IF ConnectedRehandshake THEN "restart" ELSE "none"
       IN /\ connEpochCounter' = newEp
          /\ lifetime' = [lifetime EXCEPT !.owner = @ + 1]
          /\ ResetManagerCommon(newEp, probe)
          /\ ResetRendererOnReconnect
          /\ mToR' = <<>>
    /\ UNCHANGED <<frontend, fConnEpoch, latestIid, mCtlWritten, pipeOpen, stallTime,
                 toF, fToM, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations, timer, expiry, lost, ctlRetired, prepVars>>

-----------------------------------------------------------------------------
(* Next-State Relation & Fairness                                          *)
-----------------------------------------------------------------------------

CreditCore ==
    \/ SubmitIntent
    \/ RendererRender
    \/ ManagerWriteProbe
    \/ ManagerWrite(FALSE)
    \/ ManagerWrite(TRUE)
    \/ ClientRead
    \/ ClientPrepare("none")
    \/ ClientHandoff
    \/ ClientInstall
    \/ ClientApply("none")
    \/ ClientAcknowledge(FALSE)
    \/ ClientWrite
    \/ ManagerReceive
    \/ RendererReceive
    \/ QueueTimeout("justified")
    \/ QueueTimeout("spurious")
    \/ Timeout

\* Isolate the skipped ACK + genuine terminal result without multiplying
\* every preceding interleaving by unrelated transport or resource faults.
PoisoningNext == CreditCore \/ ClientPrepare("resource_policy_terminal") \/ ClientApply("resource_policy_terminal")
LossNext == CreditCore \/ ClientAcknowledge(TRUE) \/ TransportReconnect

Next ==
    \/ CreditCore
    \/ ManagerWriteControl
    \/ OutputBudgetExpires
    \/ QueueFrameBudget
    \/ ExpireFrameWrite
    \/ RendererReceiveExpiry
    \/ PipeDrains
    \/ ClientApply("decode_fail")
    \/ ClientApply("kf_ref_miss")
    \/ ClientApply("ref_miss_1")
    \/ ClientApply("ref_miss_2")
    \/ ClientApply("resource_policy_terminal")
    \/ ClientApply("resource_policy_adapted")
    \/ ClientPrepare("decode_fail")
    \/ ClientPrepare("kf_ref_miss")
    \/ ClientPrepare("ref_miss_1")
    \/ ClientPrepare("ref_miss_2")
    \/ ClientPrepare("resource_policy_terminal")
    \/ ClientPrepare("resource_policy_adapted")
    \/ RetiredReaderPrepares
    \/ ClientAcknowledge(TRUE)
    \/ RecordAdaptation
    \/ FrontendManualRetry
    \/ InjectStaleReqKf
    \/ InjectStaleReady
    \/ PipeStalls
    \/ EmitControl
    \/ RendererCrash
    \/ TransportReconnect
    \/ ConnectedManagerRestart

Fairness ==
    /\ WF_vars(RendererRender)
    /\ WF_vars(ManagerWriteProbe)
    /\ WF_vars(ManagerWrite(FALSE))
    /\ WF_vars(ManagerWriteControl)
    /\ WF_vars(PipeDrains)
    /\ WF_vars(ClientRead)
    /\ WF_vars(ClientPrepare("none"))
    /\ WF_vars(ClientHandoff)
    /\ WF_vars(ClientInstall)
    /\ WF_vars(ClientApply("none"))
    /\ WF_vars(ClientAcknowledge(FALSE))
    /\ WF_vars(ClientWrite)
    /\ WF_vars(ManagerReceive)
    /\ WF_vars(RendererReceive)
    /\ WF_vars(RendererReceiveExpiry)
    /\ WF_vars(ExpireFrameWrite)
    /\ WF_vars(QueueTimeout("justified"))
    /\ WF_vars(Timeout)

Spec == Init /\ [][Next]_vars /\ Fairness
PoisoningSpec == Init /\ [][PoisoningNext]_vars /\ Fairness
LossSpec == Init /\ [][LossNext]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety Invariants                                                         *)
-----------------------------------------------------------------------------

BaseIsApplied ==
    (rBase > 0 /\ mReady /\ fConnEpoch = mConnEpoch) =>
        /\ fHas
        /\ fGen = rGen
        /\ fSeq >= rBase
        /\ (fSeq = rBase => fIid = rBaseIid)

AppliedMsgOK(m) ==
    (m.kind = "applied" /\ "injected" \notin DOMAIN m) =>
        /\ fHas
        /\ (fGen > m.g \/ (fGen = m.g /\ fSeq >= m.s))

SeqHasReady(s) ==
    \E i \in 1..Len(s) : s[i].kind = "ready"

SeqAppliedAfterReadyOK(s) ==
    \A i \in 1..Len(s) :
        (s[i].kind = "applied" /\ \A j \in (i + 1)..Len(s) : s[j].kind # "ready")
        => AppliedMsgOK(s[i])

AppliedMeansPublished ==
    IF cPendingAck # NoStatus /\ cPendingAck.kind = "ready"
    THEN TRUE
    ELSE /\ (cPendingAck # NoStatus => AppliedMsgOK(cPendingAck))
         /\ SeqAppliedAfterReadyOK(cOut)
         /\ (~SeqHasReady(cOut) => SeqAppliedAfterReadyOK(fToM))

ReaderWaitsForAdmission ==
    /\ (cHeld # NoItem => (slotOwner = "reader" /\ cSlot = NoItem /\ cPendingAck = NoStatus))
    /\ (slotOwner = "reader" => (cSlot = NoItem /\ cPendingAck = NoStatus))

\* macOS prepare and install (#5804): a token names one exact state, so a fork or a prepared step that holds the session's token holds the session's state, and a fork that holds the in-flight step's token holds that step's result.
TokenNamesState ==
    Prepares =>
        /\ (pForkTok = "session" => pFork = SettledState)
        /\ (pForkTok = "prepared" => (cPrep # NoPrep /\ pFork = cPrep.res.st))
        /\ ((cPrep # NoPrep /\ cPrep.cur) => cPrep.from = SettledState)

\* Under the one-slot admission, a step the reader prepares is settled on a state the session has left only after a transport was replaced, because a replaced connection's reader can still prepare on the shared fork after the resync. Within one transport the fallback is never taken for a reason the model knows about (#5804 AC2); across a reconnect the token check is what sends such a step to the ordinary settle.
StaleBaseNeedsReconnect ==
    (Prepares /\ cPrep # NoPrep /\ ~cPrep.cur) => lifetime.transport > 1

\* The prepared step belongs to the item it travels with.
PreparedStepIsHeldItem ==
    Prepares =>
        /\ ((cHeld # NoItem /\ cPrep # NoPrep) => cPrep.item = cHeld)
        /\ (cSlot # NoItem => (cPrep # NoPrep /\ cPrep.item = cSlot))
        /\ (cPrep # NoPrep => (cHeld # NoItem \/ cSlot # NoItem))

AdmittedFrameAccountedFor(f) ==
    \/ ResultInTransit(f)
    \/ StatusForFrameInSeq(mToR, f.g, f.s)
    \/ lost = f

SlotKeepsNewest ==
    /\ (mReady /\ mFlight # NoFrame => AdmittedFrameAccountedFor(mFlight))
    /\ LET f == rLease IN
           (f # NoFrame /\ mReady /\ f.connEpoch = mConnEpoch /\ fConnEpoch = mConnEpoch
            /\ f.g = mAdmG /\ f.s = mAdmS /\ f # mCur) =>
               AdmittedFrameAccountedFor(f)

\* Prepare-then-install refines ClientApply: whichever path the macOS main thread takes, install or fallback, the step leaves the session's state and its status where settling the item on the session's own state would have.
MainStepSettlesOnSession ==
    [][ (Prepares /\ slotOwner = "slot" /\ slotOwner' = "main")
        => \E fk \in FaultKinds :
              /\ FaultFitsOn(SettledState, cSlot, fk)
              /\ SettledState' = DispatchOn(SettledState, cSlot, fk).st
              /\ cPendingAck' = DispatchOn(SettledState, cSlot, fk).ack
    ]_vars

HandoffKeepsFrame ==
    [][ (cHeld.kind = "frame" /\ cHeld' = NoItem /\ mConnEpoch' = mConnEpoch)
        => (cSlot' = cHeld /\ slotOwner' = "slot") ]_vars

ControlPipeAccounting ==
    \A id \in (ctlRetired + 1)..mCtlWritten :
        \/ FrameInSeq(toF, MakeControl(id))
        \/ cHeld = MakeControl(id)
        \/ cSlot = MakeControl(id)

ResourcePolicyIsTerminal ==
    /\ (cPendingAck # NoStatus /\ cPendingAck.kind = "rejected" /\ cPendingAck.reason = "resource_policy")
         => cPendingAck.disp # "retryable"
    /\ \A i \in 1..Len(cOut) :
         (cOut[i].kind = "rejected" /\ cOut[i].reason = "resource_policy") => cOut[i].disp # "retryable"
    /\ \A i \in 1..Len(fToM) :
         (fToM[i].kind = "rejected" /\ fToM[i].reason = "resource_policy") => fToM[i].disp # "retryable"
    /\ \A i \in 1..Len(mToR) :
         (mToR[i].kind = "rejected" /\ mToR[i].reason = "resource_policy") => mToR[i].disp # "retryable"

AdaptedEvidenceValid ==
    /\ (rAdapt # NoAdapt =>
          /\ rCredit = "awaiting"
          /\ rAdapt.g = rGen
          /\ rAdapt.s = rLease.s
          /\ rAdapt.iid = rLease.iid
          /\ rAdapt.iid = latestIid
          /\ rLease.variant = "full")
    /\ (rPendingVariant = "adapted" => (rAdapt = NoAdapt /\ rNeedKf /\ rCredit = "idle"))

-----------------------------------------------------------------------------
(* Action & Temporal Properties                                              *)
-----------------------------------------------------------------------------

AppendedItem(kind) ==
    /\ Len(toF') = Len(toF) + 1
    /\ toF'[Len(toF')].kind = kind

ManagerConsumesStatus ==
    /\ fToM # <<>>
    /\ fToM' = Tail(fToM)
    /\ faults' = faults
    /\ mConnEpoch' = mConnEpoch

FrameWriteUsesFreeCredit ==
    [][ AppendedItem("frame") =>
            /\ mReady /\ mPendingProbe = "none" /\ mFlight = NoFrame
            /\ toF' = Append(toF, mFlight')
            /\ mFlight'.iid = latestIid
    ]_vars

CreditAcquisitionRequiresWrite ==
    [][ (mFlight' # NoFrame /\ mFlight' # mFlight) =>
            (mFlight = NoFrame /\ toF' = Append(toF, mFlight'))
    ]_vars

OnlyExactResultSettles ==
    [][ (ManagerConsumesStatus /\ mReady) =>
            LET msg == Head(fToM)
                sameFrame == mFlight # NoFrame /\ msg.kind \in {"applied", "rejected", "ref_miss"}
                             /\ msg.g = mFlight.g /\ msg.s = mFlight.s
                valid == sameFrame /\
                         (msg.kind = "rejected" => msg.base = mAppS) /\
                         (msg.kind = "ref_miss" => mFlight.b = msg.base /\ msg.base = mAppS /\ msg.base > 0)
            IN IF valid
               THEN /\ mFlight' = NoFrame
                    /\ mPendingProbe' = "none"
                    /\ mToR' = Append(mToR, WithPublication(msg))
                    /\ IF msg.kind = "applied"
                       THEN mAppG' = msg.g /\ mAppS' = msg.s
                       ELSE UNCHANGED <<mAppG, mAppS>>
               ELSE /\ UNCHANGED <<mFlight, mAppG, mAppS>>
                    /\ (msg.kind \in {"applied", "rejected", "ref_miss"} => mToR' = mToR)
    ]_vars

OnlyMatchingReadyOpens ==
    [][ (~mReady /\ mReady') =>
            (ManagerConsumesStatus /\ Head(fToM).kind = "ready"
             /\ mPendingProbe \in {"none", "sent"} /\ Head(fToM).epoch = mConnEpoch
             /\ fConnEpoch = mConnEpoch /\ mFlight' = NoFrame /\ mAppS' = 0)
    ]_vars

UnmatchedReadyIsInert ==
    [][ (ManagerConsumesStatus /\ Head(fToM).kind = "ready"
         /\ (mReady \/ mPendingProbe = "restart" \/ Head(fToM).epoch # mConnEpoch)) =>
            UNCHANGED <<readyVars, rendererVars, mToR, mMinAckGen, mCur, aux>>
    ]_vars

FencedStatusesAreInert ==
    [][ (ManagerConsumesStatus /\ ~mReady /\ Head(fToM).kind # "ready") =>
            UNCHANGED <<readyVars, mToR, rendererVars>>
    ]_vars

ProbePreservesLivePresentation ==
    [][ /\ (AppendedItem("probe") =>
               /\ mPendingProbe \in {"due", "restart"}
               /\ mPendingProbe' = "sent" /\ ~mReady'
               /\ pipeOpen /\ pipeOpen' /\ mCtl' = mCtl /\ mFlight' = mFlight
               /\ UNCHANGED lifetime)
        /\ ((slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "probe") =>
               /\ UNCHANGED <<fIid, fShape, fWindows>>
               /\ ~fHas' /\ fSeq' = 0 /\ cPendingAck' = ReadyMsg(cSlot.epoch))
    ]_vars

ReplacementRejectionUsesLastGood ==
    [][ (mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
         /\ mConnEpoch' = mConnEpoch /\ Head(mToR).kind = "rejected"
         /\ RendererMatchesRejection(Head(mToR)) /\ rLease.kf /\ rNeedKf
         /\ Head(mToR).base > 0) =>
           CASE Head(mToR).disp = "terminal" ->
                    (rTerminal' = MakeTerminal(rLease.iid, rLease.variant) /\ rCredit' = "idle")
             [] (Head(mToR).disp = "retryable" /\ Head(mToR).reason # "resource_policy") ->
                    (rGen' > rGen /\ rNeedKf' /\ rCredit' = "idle")
             [] OTHER -> TRUE
    ]_vars

FrameOnlyExpiryIsUnwritten ==
    [][ /\ ((expiry'.kind = "write_budget" /\ expiry' # expiry) =>
               /\ FrameWriteBlocked /\ ~mCtl
               /\ expiry' = ExpiryMsg("write_budget", mCur))
        /\ ((expiry'.kind = "recover_frame" /\ expiry' # expiry) =>
               /\ FrameWriteBlocked /\ ~mCtl
               /\ expiry = ExpiryMsg("write_budget", mCur)
               /\ mCur' = NoFrame /\ mFlight' = NoFrame
               /\ expiry' = ExpiryMsg("recover_frame", mCur))
    ]_vars

TimeoutPreservesTransport ==
    [][ (timer' # timer) =>
            UNCHANGED <<lifetime, pipeOpen, mConnEpoch, toF, fToM, mFlight>>
    ]_vars

StaleTimeoutIsInert ==
    [][ (timer # NoFrame /\ timer' = NoFrame /\ (timer # mFlight \/ ~mReady \/ mPendingProbe # "none")) =>
            UNCHANGED <<rendererVars, readyVars, mCur, mMinAckGen, mToR>>
    ]_vars

StaleExpiryIsInert ==
    [][ /\ ((expiry.kind = "write_budget" /\ expiry' # expiry /\ ~MatchesBlockedFrame) =>
               UNCHANGED <<rendererVars, readyVars, mCur, mMinAckGen, mToR, stallTime>>)
        /\ ((expiry.kind = "recover_frame" /\ expiry' = NoStatus /\
                (rCredit # "awaiting" \/
                 <<expiry.epoch, expiry.g, expiry.s>> # <<rLease.connEpoch, rLease.g, rLease.s>>)) =>
               UNCHANGED <<rendererVars, readyVars, mCur, mMinAckGen, mToR>>)
    ]_vars

LossClearsOnNewKeyframeOrDisconnect ==
    [][ (lost # NoFrame /\ lost' = NoFrame) =>
            IF lifetime.transport' # lifetime.transport
            THEN faults' = faults + 1
            ELSE /\ mReady /\ mPendingProbe = "none"
                 /\ mToR # <<>> /\ mToR' = Tail(mToR)
                 /\ Head(mToR).kind = "applied" /\ RendererMatchesLease(Head(mToR))
                 /\ rLease.kf /\ rLease.b = 0 /\ rLease.connEpoch > lost.connEpoch
                 /\ rBase' = rLease.s
    ]_vars

NoWrongBase ==
    [][ /\ ( (rCredit = "idle" /\ rCredit' = "awaiting" /\ ~rLease'.kf)
             => (fHas /\ fConnEpoch = mConnEpoch /\ fGen = rLease'.g /\ fSeq = rLease'.b /\ fIid = rBaseIid) )
        /\ ( (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
              /\ fConnEpoch' = fConnEpoch /\ cPendingAck'.kind = "applied" /\ ~cSlot.kf)
             => (fHas /\ cSlot.g = fGen /\ cSlot.b = fSeq) )
    ]_vars

MonotonicCommitSeq ==
    [][ (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
         /\ fConnEpoch' = fConnEpoch /\ cPendingAck'.kind = "applied" /\ fHas)
        => (fGen' >= fGen /\ fSeq' > fSeq)
    ]_vars

\* The status rule of the shared core (Model::handle_checked, frame::status), which decides every frame on both frontends once #5802 lands.
\* A frame of the current epoch that is not from an older generation gets exactly one status, for its own identity, whatever earlier frames were answered: a repeated terminal rejection is sent again, never suppressed.
\* A probe gets its Ready. Commands outside a transaction (a control item, Delivery::Commands), a frame from an expired epoch, and a frame from a generation older than the committed one (Admission::Drop) get no status.
StatusPerItem ==
    [][ (slotOwner = "slot" /\ slotOwner' = "main")
        => CASE cSlot.kind = "frame" /\ cSlot.connEpoch = fConnEpoch /\ ~OlderGeneration(cSlot) ->
                    /\ cPendingAck'.kind \in {"applied", "rejected", "ref_miss"}
                    /\ cPendingAck'.g = cSlot.g
                    /\ cPendingAck'.s = cSlot.s
             [] cSlot.kind = "probe" ->
                    cPendingAck' = ReadyMsg(cSlot.epoch)
             [] OTHER ->
                    cPendingAck' = NoStatus
    ]_vars

IdentityMovesForward ==
    [][ /\ ( (Len(toF') = Len(toF) + 1 /\ toF' = Append(toF, toF'[Len(toF')])
              /\ toF'[Len(toF')].kind = "frame" /\ mConnEpoch' = mConnEpoch /\ mAdmG > 0)
             => (toF'[Len(toF')].g >= mAdmG /\ toF'[Len(toF')].s > mAdmS) )
        /\ ( (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
              /\ fConnEpoch' = fConnEpoch /\ cPendingAck'.kind = "applied" /\ fHas)
             => (fGen' >= fGen /\ fSeq' > fSeq) )
    ]_vars

OnlyMatchingAppliedAdvances ==
    [][ (rBase' > rBase)
        => (mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
            /\ spuriousTimeouts' = spuriousTimeouts /\ mConnEpoch' = mConnEpoch
            /\ Head(mToR).kind = "applied"
            /\ rCredit = "awaiting" /\ Head(mToR).g = rGen /\ Head(mToR).s = rLease.s
            /\ rCredit' = "idle" /\ rBase' = rLease.s /\ rBaseIid' = rLease.iid)
    ]_vars

StaleStatusIsInert ==
    [][ (mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
         /\ spuriousTimeouts' = spuriousTimeouts /\ mConnEpoch' = mConnEpoch
         /\ IsStaleForRenderer(Head(mToR)))
        => UNCHANGED rendererVars
    ]_vars

RecoveryClearsOnKeyframeAck ==
    [][ (rNeedKf /\ ~rNeedKf')
        => ( mConnEpoch' > mConnEpoch
             \/ (mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
                 /\ spuriousTimeouts' = spuriousTimeouts /\ Head(mToR).kind = "applied"
                 /\ rCredit = "awaiting" /\ rLease.kf /\ Head(mToR).g = rGen
                 /\ Head(mToR).s = rLease.s /\ rCredit' = "idle" /\ rBase' = rLease.s) )
    ]_vars

SlowReaderKeepsConnection ==
    [][ (mReady /\ ~pipeOpen /\ faults' = faults)
        => (lifetime.transport' = lifetime.transport /\ mReady' = mReady)
    ]_vars

RetainedControlWritten ==
    [][ (mCtl /\ ~mCtl' /\ lifetime' = lifetime)
        => (pipeOpen /\ pipeOpen' /\ mCtlWritten' = mCtlWritten + 1
            /\ toF' = Append(toF, MakeControl(mCtlWritten')))
    ]_vars

WrittenControlsSurviveOwnerLoss ==
    [][ (lifetime.owner' # lifetime.owner) =>
            UNCHANGED <<pipeOpen, toF, cHeld, cSlot, ctlRetired, mCtlWritten>>
    ]_vars

ControlDeliveryOrder ==
    [][ (lifetime.transport' = lifetime.transport /\ ctlRetired' # ctlRetired) =>
            (ctlRetired' = ctlRetired + 1 /\ cSlot = MakeControl(ctlRetired') /\ slotOwner' = "main")
    ]_vars

\* Whether the main thread's step on cSlot settles it without an environment fault. On macOS an installed step's fault was chosen and counted when the reader prepared it (#5804), so the step records it.
MainStepFaultFree ==
    IF Prepares /\ cPrep # NoPrep /\ ~(InstallChecksBase /\ ~cPrep.cur)
    THEN cPrep.fk = "none"
    ELSE faults' = faults

KeyframeAppliesFromEmpty ==
    [][ (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
         /\ cSlot.connEpoch = fConnEpoch /\ cSlot.kf
         /\ ~SeqRejected(cSlot)
         /\ MainStepFaultFree)
        => (fHas' /\ fGen' = cSlot.g /\ fSeq' = cSlot.s /\ fIid' = cSlot.iid)
    ]_vars

PublishIsWholeOrNothing ==
    [][ (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
         /\ cPendingAck'.kind \in {"rejected", "ref_miss"})
        => UNCHANGED frontendStateVars
    ]_vars

DeltaRefMissIsTargeted ==
    [][ /\ ( (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
              /\ cSlot.connEpoch = fConnEpoch
              /\ ~SeqRejected(cSlot)
              /\ ~cSlot.kf
              /\ fHas /\ cSlot.g = fGen /\ cSlot.b = fSeq
              /\ cPendingAck'.kind \in {"rejected", "ref_miss"}
              /\ (cPendingAck'.kind = "rejected" => cPendingAck'.reason = "missing_window_reference"))
             => (cPendingAck'.kind = "ref_miss" /\ fResync' = fResync) )
        /\ ( (mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
              /\ spuriousTimeouts' = spuriousTimeouts /\ mConnEpoch' = mConnEpoch
              /\ Head(mToR).kind = "ref_miss"
              /\ RendererMatchesRefMiss(Head(mToR))
              /\ Head(mToR).wid \in IntentWindows(latestIid)
              /\ ~rNeedKf /\ rBase > 0)
             => (rGen' = rGen /\ rBase' = rBase /\ ~rNeedKf' /\ Head(mToR).wid \in rHydrateWins') )
    ]_vars

AdaptedRetryBounded ==
    [][ /\ ( (rPendingVariant = "full" /\ rPendingVariant' = "adapted")
             => \/ ( mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
                     /\ spuriousTimeouts' = spuriousTimeouts /\ mConnEpoch' = mConnEpoch
                     /\ Head(mToR).kind = "rejected" /\ Head(mToR).disp = "adapted"
                     /\ RendererMatchesRejection(Head(mToR))
                     /\ rAdapt # NoAdapt /\ rAdapt.g = Head(mToR).g /\ rAdapt.s = Head(mToR).s
                     /\ rAdapt.iid = latestIid /\ rLease.iid = latestIid
                     /\ rLease.variant = "full" /\ rAdapt' = NoAdapt /\ rGen' > rAdapt.g )
                \/ ( AppendedItem("probe") /\ mCur # NoFrame /\ mCur.iid = latestIid
                     /\ mCur.variant = "adapted" )
                \/ ( rLease.iid = latestIid /\ rCredit = "awaiting"
                     /\ rLease.variant = "adapted" /\ rAdapt = NoAdapt
                     /\ rCredit' = "idle" /\ rGen' > rGen
                     /\ faults' = faults /\ mConnEpoch' = mConnEpoch
                     /\ \/ (timer = rLease /\ timer = mFlight /\ timer' = NoFrame)
                        \/ (expiry.kind = "recover_frame" /\ expiry' = NoStatus /\ RendererMatchesLease(expiry))
                        \/ ( mToR # <<>> /\ mToR' = Tail(mToR)
                             /\ spuriousTimeouts' = spuriousTimeouts
                             /\ \/ (Head(mToR).kind = "req_kf" /\ RendererMatchesReqKf(Head(mToR)))
                                \/ (Head(mToR).kind = "ref_miss" /\ RendererMatchesRefMiss(Head(mToR)))
                                \/ (Head(mToR).kind = "rejected" /\ RendererMatchesRejection(Head(mToR))
                                    /\ Head(mToR).disp = "retryable"
                                    /\ Head(mToR).reason # "resource_policy") ) ) )
        /\ ( (rCredit = "idle" /\ rCredit' = "awaiting" /\ rLease'.variant = "adapted")
             => (rPendingVariant = "adapted" /\ rPendingVariant' = "full" /\ rLease'.kf /\ rLease'.iid = latestIid) )
        /\ ( (latestIid' > latestIid)
             => (rPendingVariant' = "full" /\ rAdapt' = NoAdapt) )
        /\ ( (mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
              /\ spuriousTimeouts' = spuriousTimeouts /\ mConnEpoch' = mConnEpoch
              /\ Head(mToR).kind = "rejected" /\ RendererMatchesRejection(Head(mToR))
              /\ rLease.variant = "adapted" /\ Head(mToR).reason = "resource_policy")
             => (rCredit' = "idle" /\ rTerminal' = MakeTerminal(rLease.iid, "adapted") /\ rPendingVariant' = "full") )
    ]_vars

TerminalFailureStopsUnchangedRetry ==
    [][ /\ ( (mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
              /\ spuriousTimeouts' = spuriousTimeouts /\ mConnEpoch' = mConnEpoch
              /\ Head(mToR).kind = "rejected"
              /\ RendererMatchesRejection(Head(mToR))
              /\ ( Head(mToR).disp = "terminal"
                   \/ (Head(mToR).disp = "adapted"
                       /\ (rAdapt = NoAdapt \/ rAdapt.g # Head(mToR).g \/ rAdapt.s # Head(mToR).s \/ rLease.variant # "full")) ))
             => (rCredit' = "idle" /\ rTerminal' = MakeTerminal(rLease.iid, rLease.variant)) )
        /\ ( (rTerminal # NoTerminal /\ latestIid = rTerminal.iid)
             => ~(rCredit = "idle" /\ rCredit' = "awaiting"
                  /\ rLease'.iid = rTerminal.iid /\ rLease'.variant = rTerminal.variant) )
    ]_vars

\* Witness constraint for bugs/unwritten-replacement-drops-retry.cfg (#5756): allow manual Retry only on a nonzero observed publication base with an unwritten replacement queued behind backpressure and no written flight.
UnwrittenRetryWitnessAction ==
    /\ ( (Len(cOut') > Len(cOut) /\ cOut'[Len(cOut')].kind = "req_kf")
         => (mAppS > 0 /\ mRejG > 0 /\ mFlight = NoFrame /\ mCur # NoFrame /\ ~pipeOpen) )
    /\ ( (mReady /\ fToM # <<>> /\ fToM' = Tail(fToM) /\ Head(fToM).kind = "req_kf")
         => (mAppS > 0 /\ mRejG > 0 /\ mFlight = NoFrame /\ mCur # NoFrame /\ ~pipeOpen) )

ReqKfExactMatch(msg) ==
    /\ msg.g > 0
    /\ msg.base = mAppS
    /\ \/ (mFlight # NoFrame /\ msg.g = mFlight.g)
       \/ (mRejG > 0 /\ msg.g = mRejG)

RejectedGenRetryCorrelated ==
    [][ /\ ( (ManagerConsumesStatus /\ mReady /\ Head(fToM).kind = "req_kf") =>
             LET msg == Head(fToM)
             IN /\ UNCHANGED <<readyVars, mCur>>
                /\ IF ReqKfExactMatch(msg)
                   THEN mToR' = Append(mToR, WithPublication(msg))
                   ELSE mToR' = mToR )
        /\ ( (ManagerConsumesStatus /\ mReady /\ ValidResult(mFlight, Head(fToM))) =>
             CASE Head(fToM).kind = "applied" -> mRejG' = 0
               [] Head(fToM).kind = "ref_miss" -> mRejG' = 0
               [] Head(fToM).kind = "rejected" ->
                    mRejG' = IF Head(fToM).disp = "terminal" THEN 0 ELSE Head(fToM).g
               [] OTHER -> TRUE )
        /\ ( (ManagerConsumesStatus /\ ~mReady /\ mReady') =>
             mRejG' = 0 )
        /\ ( (lifetime' # lifetime) =>
             (mRejG' = 0 /\ rRejG' = 0) )
        /\ ( (mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
              /\ spuriousTimeouts' = spuriousTimeouts /\ mConnEpoch' = mConnEpoch
              /\ Head(mToR).kind = "req_kf"
              /\ LET msg == Head(mToR)
                 IN /\ rCredit = "awaiting"
                    /\ rGen > 0
                    /\ rTerminal = NoTerminal
                    /\ msg.epoch = rLease.connEpoch
                    /\ msg.base = msg.retained
                    /\ msg.base >= rBase
                    /\ msg.base < rLease.s
                    /\ rRejG > 0
                    /\ msg.g = rRejG) =>
             (rGen' > rGen /\ rCredit' = "idle" /\ rNeedKf' /\ mCur' = NoFrame) )
      ]_vars

NoRecoveryLoop ==
    [](rNeedKf => <> (~rNeedKf \/ (rTerminal # NoTerminal /\ rTerminal.iid = latestIid /\ rCredit = "idle")))

SettledAt(i) ==
    /\ mFlight = NoFrame
    /\ mPendingProbe = "none"
    /\ ctlRetired = mCtlWritten
    /\ \/ (i = 0 /\ mReady /\ fConnEpoch = mConnEpoch /\ ~mCtl /\ ~fResync /\ rCredit = "idle" /\ fIid = 0 /\ mRejG = 0 /\ rRejG = 0)
       \/ (i > 0 /\ mReady /\ fConnEpoch = mConnEpoch /\ ~mCtl
           /\ fHas /\ fIid = i /\ rBase = fSeq /\ rBaseIid = i
           /\ ~rNeedKf /\ ~fResync /\ rCredit = "idle" /\ fWindows = IntentWindows(i)
           /\ mRejG = 0 /\ rRejG = 0)
       \/ (i > 0 /\ mReady /\ fConnEpoch = mConnEpoch /\ ~mCtl
           /\ rTerminal # NoTerminal /\ rTerminal.iid = i /\ ~fResync /\ rCredit = "idle"
           /\ (IF fHas THEN rBase <= fSeq ELSE rBase = 0)
           /\ rRejG = 0)

Progress == <>[] SettledAt(latestIid)

\* The dedicated loss slice has no rejection or owner failure. A real
\* disconnect is an alternative end to the obligation, not reset recovery.
LostResultRecoversInPlace == (lost # NoFrame) ~> (lost = NoFrame)

====
