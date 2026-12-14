--------------------------- MODULE FrameProtocol ---------------------------
\* The frame transaction protocol between the BEAM and a frontend, as docs/PROTOCOL.md ("Frame Transactions") describes it and as the code implements it today. It describes today's design; it is not a redesign. Every action below names the code that performs it.
\*
\* Four parties exchange frames and statuses over three lossless FIFO channels. The Editor produces render intents (a counter here, because only the latest intent matters to the protocol). The renderer (MingaEditor.Renderer.Server) owns the frame credit, the recovery generation, the acknowledged base and the next frame_seq. The frontend manager (MingaEditor.Frontend.Manager) admits frames into the Port with back-pressure and filters acknowledgements against its admission and acknowledgement watermarks. The frontend (the macOS CommandDispatcher or the shared Go frame.State used by the TUI) stages, validates and commits each frame, then reports it applied or rejected.
\*
\* The Rust frontend is modelled before it is built (#5401), so its code is written against a design TLC has already checked. It is a third frontend kind, "rust", whose steps between the pipe and the committed model are separate actions: a reader thread, a one-slot handoff, the apply and the acknowledgement on the main loop, and a writer thread. checks/rust-client.cfg checks it. Its rows in the table below name the code in the minga-model crate (#5482 built the connection, #5481 the state crate) and in the GTK app that drives it (rust/minga-gtk, #5484), and sources.txt lists those files.
\*
\* toF carries frames from the manager to the frontend (the Port pipe). fToM carries frontend events to the manager. mToR carries what the manager broadcasts, which the Editor forwards to the renderer in order, so those two hops collapse into one FIFO.
\*
\* Action to code map. BEAM paths are under lib/minga_editor/ and Rust paths under rust/minga-model/src/, except the GTK app's, which are named from rust/; sources.txt lists every file named here.
\*   NewIntent: renderer/frame_handler.ex enqueue/4; renderer/state.ex reserve_submission_sequence/2, coalesce_frame/2
\*   RendererRender: renderer/frame_handler.ex dispatch/2 ({:do_render, _}), run/3, await_or_commit/3, advance/1; frontend/emit.ex frame_base/4, emit_encoded_frame/7; renderer/ack_lease.ex start/3; frontend/manager/output_handler.ex admit_commands/2, admit_frame/2; frontend/manager/output_pressure.ex obsolete_frame?/2, enqueue/2
\*   ManagerWrite: output_handler.ex attempt_output/1, attempt_next_output/1, attempt_current/1, current_admitted/1, admit_successor/2, retry/2; output_pressure.ex admitted/1; frontend/manager/pending_frame.ex follows?/2
\*   ManagerReceive: frontend/manager.ex handle_info/2 ({port, {:data, _}}), handle_ready/5; output_handler.ex frame_applied/4; output_pressure.ex acknowledge/3, stale_ack?/3; lib/minga_editor.ex handle_info/2 forwards applied, rejected, window_ref_miss and request_keyframe to the renderer
\*   FrontendReceive: macos/Sources/Renderer/CommandDispatcher.swift beginTransaction, commitTransaction, reject; macos/Sources/Renderer/PreparedFrameTransaction.swift (keyframe seeding); go/internal/protocol/commands.go (begin_frame and commit_frame decoding); go/internal/frame/state.go State.Push, State.Prepare, State.Commit, State.Reject; go/internal/frame/windows.go validateWindowReferences, prepareGutterCandidate (keyframe seeding and retained references); go/tui/internal/ui/frame_projection.go applyCommands, commitFrame, reportFrameResult (TUI publication and status delivery)
\*   FrontendFault: macos/Sources/Renderer/CommandDispatcher.swift decodedFrameFailed; go/internal/port/reader.go DecodePacket (stream-error marker); go/internal/frame/state.go State.Push (rejects in-frame stream errors), State.Prepare and miss (window_ref_miss)
\*   FrontendManualRetry: macos/Sources/ContentView.swift ResyncOverlay onRetry (macOS only; the Go TUI's EncodeRequestKeyframe in go/internal/protocol/events.go has no caller)
\*   RecvApplied: renderer/ack_handler.ex handle/2 (frame_applied); renderer/caches.ex acknowledge_frame/3; renderer/frame_handler.ex advance/1
\*   RecvRejected: ack_handler.ex handle/2 (frame_rejected); renderer/recovery_handler.ex status/2, apply_retry/3; renderer/recovery_decision.ex decide/3; renderer/state.ex reserve_retry_sequence/2, reserve_recovery_context/1, reset_frontend/3
\*   RecvRefMiss: ack_handler.ex handle/2 (window_ref_miss); recovery_handler.ex window/3
\*   RecvRequest: lib/minga_editor.ex handle_info/2 (request_keyframe); renderer/server.ex request_recovery/3; recovery_handler.ex request/3
\*   ResetConnection (a ready reaching the renderer): lib/minga_editor.ex handle_info/2 ({:ready, _, _}); renderer.ex reset_connection/1; recovery_handler.ex reset/4
\*   Timeout: ack_lease.ex start/3 (the timer); ack_handler.ex timeout/3; recovery_handler.ex status/2
\*   OutputBudgetExpires: output_handler.ex retry_or_recover_current/2, require_keyframe_recovery/2; output_pressure.ex classify_timeout/3, require_recovery/2; frontend/manager.ex terminate_transport_info/1
\*   StallBegins, PipeDrains: output_handler.ex port_admission/2 (a :nosuspend write is refused while the reader is behind)
\*   RetainControl: output_handler.ex admit_control_batch/3, retain_control/3
\*   RendererRestart: supervisor.ex (rest_for_one); renderer/server.ex init/1; frontend/manager.ex handle_call(:reserve_recovery_context, _, _), and handle_call({:subscribe, _}, _, _) replaying ready to the new Editor
\*   FreshConnection: frontend/manager.ex init/1 and terminate_transport_*; macos/Sources/Renderer/CommandDispatcher.swift replaceConnection(with:); macos/Sources/MingaApp.swift connectProtocol; a new Go TUI process starts from zero
\*   MacManagerRestartAction: supervisor.ex restarts the manager, renderer and Editor; in connected mode the macOS process keeps its pipes and its committed watermarks
\*   ClientRead: connection/reader.rs run, the reader thread's loop, calls connection/handoff.rs Slot::acquire, which blocks until the reader owns the slot, before each read; reader.rs read_transaction then reads packets (read_packet) until Assembler::next has decoded one whole transaction, from begin_frame to commit_frame, into a connection/delivery.rs Delivery on the reader thread. A transaction it cannot decode becomes Delivery::Failed, which crosses the slot the same way
\*   ClientHandoff: handoff.rs Slot::offer puts the Delivery in the slot the reader already owns; connection/mod.rs Connection::deliver gives the slot back (handoff.rs Slot::release, through its Release guard) only when the main loop's handler for the item has returned
\*   ClientApply: mod.rs Connection::deliver takes the item on the main loop (handoff.rs Slot::take) and runs the app's handler, rust/minga-gtk/src/app.rs Shell::handle (called from Shell::pump), which calls model.rs Model::handle_checked with rust/minga-gtk/src/shell/chrome.rs Chrome::stage as the caller's check, run on a copy of the chrome the last published frame left. For a whole transaction (Delivery::Frame) handle_checked calls Model::apply_checked; frame.rs validate checks the whole transaction against the committed model, staging it on a copy (Candidate) and returning Decision::Publish only when every command and the finished model pass (Outcome and ContentValid here; Candidate::new starts a keyframe with no windows). apply_checked runs the check only on Decision::Publish, giving it the model the frame would leave. Chrome::stage builds the chrome the frame would leave without changing the installed chrome, starting a keyframe from empty retained chrome, and refuses the frame with invalid_retained_rows when a gui_gutter does not fit what it retains, including an authorship update that rust/minga-gtk/src/editor/authorship.rs Authorship::resolve refuses. A refusal by the check goes down the rejection path: apply_checked passes the Decision::Publish and the check's Err(reason) to model.rs Model::publish, which runs, answers the frame as Decision::Reject for that reason and installs nothing, apply_checked returns no chrome, and the handler installs none. When the check passes, Model::publish installs the model in one assignment and apply_checked returns the staged chrome, which the handler installs in the shell's chrome cell in the same handler call, after the publish and before Connection::deliver queues the status, with no other main-loop work between the two assignments (together they are Publish here). ClientApply("reject") is a frame validate rejects for a reason the model does not track: a transaction whose begin_frame decoded but which the reader could not decode whole (Delivery::Failed, which handle_checked passes to Model::apply, without the caller's check, as FrameEnd::DecodeFailure or FrameEnd::Truncated), which includes an 0xA9 with an unknown version or mode, or a content fault such as a keyframe's missing window reference (missing_window_reference); and a frame validate would publish that Chrome::stage refuses. ClientApply("refmiss") is a delta that refers to a window the committed model does not hold (Decision::RefMiss); validate never answers a keyframe with it, as the guard f.b # 0 says. Outside the model: once a protocol_error has halted the app (Effect::ProtocolError), Shell::handle takes each item and neither applies nor answers it. The BEAM sends protocol_error only in answer to a ready whose protocol_version does not match, and then does not mark the frontend ready (frontend/manager.ex handle_ready/5, reject_protocol_mismatch/3) and admits no frame to it (frontend/manager/output_handler.ex), so this model, which starts from a ready that matched, has no step for it
\*   ClientAcknowledge: frame.rs status builds frame_applied, frame_rejected or window_ref_miss from the Decision apply_checked ends with, so from the check's refusal too, with the last applied frame_seq from before the apply, and frame_applied only for a Decision::Publish the check passed; Model::handle_checked returns it to the handler in rust/minga-gtk/src/app.rs Shell::handle, which returns it unchanged in Handled to Connection::deliver, which queues it (connection/writer.rs Outbox::push) after the handler, and so the publish and the chrome install, has returned, and before the item's effects (Shell::run_effects, then Shell::present) run. For a rejected frame the handler first queues a log_message through Shell::send, so that message precedes the status on the wire; the model does not track log_message, which changes no watermark
\*   ClientWrite: writer.rs run, the writer thread's loop, which writes the queue's messages in the order Outbox::push queued them (Outbox::next_batch)
\*   FreshConnection for the Rust client: mod.rs Connection::open builds the one value (Connection) that owns the reader thread, the slot and the writer queue of a connection generation, and queues ready before it starts either thread, so ready is the first message queued; model.rs Model::new starts with nothing committed and no retained windows. Stdin EOF or a failed read ends the connection in reader.rs run and a failed write in writer.rs run, both through handoff.rs Slot::end, and Connection::deliver then reports Step::Ended once. The process exits on that and the manager starts a new one: rust/minga-gtk/src/app.rs Shell::grid_changed opens the Connection, and Shell::pump passes Step::Ended to Shell::end, which finishes or drops the Connection and quits the app
\*   DuplicateReady: a deliberate over-approximation with no code path today. macos/Sources/Views/Editor/EditorNSView.swift sends ready from setFrameSize and announceReadyIfLaidOut, but both check readySent, which only invalidateConnection resets. The model lets a second ready arrive anyway so a future change that sends one is already covered.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    NIntents,                 \* render intents the Editor produces
    MaxFaults,                \* crashes, reconnects, stalls and other faults
    StallTicks,               \* timer firings one stall lasts long enough for
    MaxGeneration,            \* generations a bounded run may reach; more is a loop
    ShapeChanges,             \* intents whose windows switch kind (#3886)
    Frontends,                \* subset of {"macos", "tui"} to check
    RendererReservesContext,  \* FALSE reintroduces #3274
    RequestsCorrelated,       \* FALSE reintroduces #3278
    KeyframeStartsEmpty,      \* FALSE reintroduces #3886
    SlowReaderIsBackPressure, \* TRUE is the back-pressure rule of #4695, today's design; FALSE is the old rule (#4666)
    MacManagerRestart,        \* TRUE lets a connected-mode manager restart
    SlotPolicy,               \* how the Rust reader treats a full slot: "admit" (the design: it never is, because the reader takes the slot before it reads), "read-ahead" (a bug) or "drop-newest" (a bug)
    AckAfterPublish,          \* FALSE makes the Rust client acknowledge at the handoff, before the main loop publishes (a bug)
    ConnectionOwned,          \* FALSE lets the Rust reader, slot and writer of an old connection deliver into the new one (a bug)
    RejectPublishesNothing    \* FALSE lets the Rust client record a rejected frame's frame_seq as committed (a bug)

VARIABLES
    \* Editor and environment
    nextIntent, faults, stallTime,
    \* Renderer
    rGen, rBase, rBaseIid, rNext, rCredit, rAttempt, rLease, rSucc,
    \* Frontend manager
    mReady, mMinAck, mAdmG, mAdmS, mAppG, mAppS, mCur, mRepl, mCtl, pipeOpen,
    \* Frontend
    feKind, fHas, fGen, fSeq, fIid, fResync, fResyncGen,
    \* Rust client: the reader's decoded frame, the one-slot handoff, the status the main loop owes, and the writer's queue
    cHeld, cSlot, cAck, cOut,
    \* Channels
    toF, fToM, mToR,
    \* Ghost state that only the properties read
    lastWritten, rewound, wrongBase, ackMismatch, stallResets, lastRead

editor   == <<nextIntent, faults, stallTime>>
renderer == <<rGen, rBase, rBaseIid, rNext, rCredit, rAttempt, rLease, rSucc>>
manager  == <<mReady, mMinAck, mAdmG, mAdmS, mAppG, mAppS, mCur, mRepl, mCtl, pipeOpen>>
frontend == <<feKind, fHas, fGen, fSeq, fIid, fResync, fResyncGen>>
client   == <<cHeld, cSlot, cAck, cOut>>
channels == <<toF, fToM, mToR>>
ghosts   == <<lastWritten, rewound, wrongBase, ackMismatch, stallResets, lastRead>>
vars == <<editor, renderer, manager, frontend, client, channels, ghosts>>

Max(a, b) == IF a > b THEN a ELSE b

\* A frame on the wire: generation, frame_seq, base_frame_seq, the intent it shows and (ghost) the intent the BEAM believes its base shows.
NoFrame == [g |-> 0, s |-> 0, b |-> 0, iid |-> 0, biid |-> 0]
NoSucc  == [iid |-> 0, seq |-> 0]
NoAttempt == [iid |-> 0, seq |-> 0, kf |-> FALSE]

\* Statuses and events. "last" is the frontend's last applied frame_seq. An applied status also carries (as a ghost) the intent the frontend applied.
Applied(g, s, i)     == [t |-> "applied", g |-> g, s |-> s, last |-> i]
Rejected(g, s, l)    == [t |-> "rejected", g |-> g, s |-> s, last |-> l]
RefMiss(g, s, l)     == [t |-> "refmiss", g |-> g, s |-> s, last |-> l]
RequestKf(g, l)      == [t |-> "reqkf", g |-> g, s |-> 0, last |-> l]
Ready                == [t |-> "ready", g |-> 0, s |-> 0, last |-> 0]
NoStatus             == [t |-> "none", g |-> 0, s |-> 0, last |-> 0]

\* Whether an intent's windows have the second kind (buffer vs review).
Shape(i) == Cardinality({j \in ShapeChanges : j <= i}) % 2

-----------------------------------------------------------------------------
(* Manager helpers *)

\* OutputPressure.reserve_recovery_context/1.
ReservedGen   == Max(mMinAck, Max(mAdmG, mAppG)) + 1
ReservedFloor == Max(mAdmS, mAppS) + 1

\* OutputPressure.stale_ack?/3.
StaleAck(g, s) ==
    \/ g < mMinAck
    \/ g > mAdmG
    \/ g = mAdmG /\ s > mAdmS
    \/ g < mAppG
    \/ g = mAppG /\ s <= mAppS

\* PendingFrame.follows?/2.
Follows(next, prev) == next.b = 0 \/ next.b = prev.s

-----------------------------------------------------------------------------
(* Renderer helpers *)

\* State.latest_successor/2: the newest coalesced intent, else the fallback.
LatestIid(fallback) == IF rSucc.iid # 0 THEN rSucc.iid ELSE fallback

\* State.reserve_retry_sequence/2: reuse the queued successor's identity when it is newer than the rejected attempt, else the next unused sequence.
RetrySeq(rejected) ==
    IF rSucc.seq > rejected THEN rSucc.seq ELSE Max(rejected + 1, rNext)

\* RecoveryHandler.apply_retry/3 with force_keyframe?, RecoveryHandler.reset/4 and the reservation they share. planGen is RecoveryDecision's generation. Today the manager reserves the generation and a sequence floor and revokes retained frames. With #3274 reintroduced the renderer counts on its own.
StartKeyframe(iid, seq, planGen) ==
    LET g == IF RendererReservesContext THEN Max(planGen, ReservedGen) ELSE planGen
        floor == IF RendererReservesContext THEN ReservedFloor ELSE 0
    IN /\ rGen' = g
       /\ rBase' = 0
       /\ rBaseIid' = 0
       /\ rNext' = Max(Max(rNext, seq + 1), floor)
       /\ rCredit' = "scheduled"
       /\ rAttempt' = [iid |-> iid, seq |-> seq, kf |-> TRUE]
       /\ rLease' = NoFrame
       /\ rSucc' = NoSucc
       /\ IF RendererReservesContext
             THEN /\ mMinAck' = ReservedGen
                  /\ mCur' = NoFrame
                  /\ mRepl' = NoFrame
                  /\ UNCHANGED <<mReady, mAdmG, mAdmS, mAppG, mAppS, mCtl, pipeOpen>>
             ELSE UNCHANGED manager

\* Retry the rejected or timed-out lease as a keyframe in a new generation.
RecoverLease ==
    StartKeyframe(LatestIid(rLease.iid), RetrySeq(rLease.s), rLease.g + 1)

\* RecoveryHandler.reset/4 after a ready: a keyframe of the current editor state. The submission reserved its sequence before the reservation.
ResetConnection ==
    StartKeyframe(nextIntent, rNext, rGen + 1)

\* FrameHandler.advance/1: run the coalesced successor or go idle.
Advance ==
    IF rSucc.iid # 0
       THEN /\ rCredit' = "scheduled"
            /\ rAttempt' = [iid |-> rSucc.iid, seq |-> rSucc.seq, kf |-> FALSE]
       ELSE /\ rCredit' = "idle"
            /\ rAttempt' = NoAttempt

\* The renderer state a fresh Renderer.Server starts with (State.new/1). It reserves {generation, next_frame_seq} from the manager in init/1.
RendererInit(gen, next) ==
    /\ rGen' = gen
    /\ rBase' = 0
    /\ rBaseIid' = 0
    /\ rNext' = next
    /\ rCredit' = "idle"
    /\ rAttempt' = NoAttempt
    /\ rLease' = NoFrame
    /\ rSucc' = NoSucc

-----------------------------------------------------------------------------
(* Initial state: a fresh connection whose frontend has just sent ready. *)

Init ==
    /\ nextIntent = 1
    /\ faults = 0 /\ stallTime = 0
    /\ rGen = 1 /\ rBase = 0 /\ rBaseIid = 0 /\ rNext = 1
    /\ rCredit = "idle" /\ rAttempt = NoAttempt /\ rLease = NoFrame /\ rSucc = NoSucc
    /\ mReady = FALSE
    /\ mMinAck = 1  \* the renderer's init reservation
    /\ mAdmG = 0 /\ mAdmS = 0 /\ mAppG = 0 /\ mAppS = 0
    /\ mCur = NoFrame /\ mRepl = NoFrame /\ mCtl = FALSE /\ pipeOpen = TRUE
    /\ feKind \in Frontends
    /\ fHas = FALSE /\ fGen = 0 /\ fSeq = 0 /\ fIid = 0
    /\ fResync = FALSE /\ fResyncGen = 0
    \* The Rust client's ready is queued for its writer thread like every other outbound message.
    /\ cHeld = NoFrame /\ cSlot = NoFrame /\ cAck = NoStatus
    /\ cOut = IF feKind = "rust" THEN <<Ready>> ELSE <<>>
    /\ toF = <<>> /\ fToM = (IF feKind = "rust" THEN <<>> ELSE <<Ready>>) /\ mToR = <<>>
    /\ lastWritten = NoFrame /\ lastRead = NoFrame
    /\ rewound = FALSE /\ wrongBase = FALSE /\ ackMismatch = FALSE /\ stallResets = 0

-----------------------------------------------------------------------------
(* Editor *)

NewIntent ==
    /\ nextIntent < NIntents
    /\ nextIntent' = nextIntent + 1
    /\ rNext' = rNext + 1
    /\ IF rCredit = "idle"
          THEN /\ rCredit' = "scheduled"
               /\ rAttempt' = [iid |-> nextIntent + 1, seq |-> rNext, kf |-> FALSE]
               /\ UNCHANGED rSucc
          ELSE /\ rSucc' = [iid |-> nextIntent + 1, seq |-> rNext]
               /\ UNCHANGED <<rCredit, rAttempt>>
    /\ UNCHANGED <<faults, stallTime, rGen, rBase, rBaseIid, rLease, manager, frontend, client, channels, ghosts>>

-----------------------------------------------------------------------------
(* Renderer *)

\* Render the scheduled attempt and offer it to the manager in one call. A manager that has not seen ready refuses it, and the renderer moves on.
RendererRender ==
    /\ rCredit = "scheduled"
    /\ LET b == IF rAttempt.kf \/ rBase = 0 THEN 0 ELSE rBase
           f == [g |-> rGen, s |-> rAttempt.seq, b |-> b, iid |-> rAttempt.iid,
                 biid |-> IF b = 0 THEN 0 ELSE rBaseIid]
       IN IF ~mReady
             THEN /\ Advance
                  /\ UNCHANGED <<rLease, rSucc, manager>>
             ELSE /\ rCredit' = "awaiting"
                  /\ rLease' = f
                  /\ UNCHANGED <<rAttempt, rSucc>>
                  /\ CASE f.g < mMinAck  -> UNCHANGED manager  \* obsolete
                       [] mCur = NoFrame -> /\ mCur' = f
                                            /\ UNCHANGED <<mReady, mMinAck, mAdmG, mAdmS, mAppG, mAppS, mRepl, mCtl, pipeOpen>>
                       [] OTHER          -> /\ mRepl' = f
                                            /\ UNCHANGED <<mReady, mMinAck, mAdmG, mAdmS, mAppG, mAppS, mCur, mCtl, pipeOpen>>
    /\ UNCHANGED <<editor, rGen, rBase, rBaseIid, rNext, frontend, client, channels, ghosts>>

\* Whether the status for the outstanding lease can still reach the renderer.
LeaseFrame(f) == f.g = rLease.g /\ f.s = rLease.s
LeaseStatus(m) == m.t \in {"applied", "rejected", "refmiss"} /\ LeaseFrame(m)
AckCanArrive ==
    \/ LeaseFrame(mCur) \/ LeaseFrame(mRepl)
    \/ \E i \in 1..Len(toF) : LeaseFrame(toF[i])
    \/ \E i \in 1..Len(fToM) : LeaseStatus(fToM[i])
    \/ \E i \in 1..Len(mToR) : LeaseStatus(mToR[i])
    \* Inside the Rust client: decoded, waiting in the slot, owed by the main loop, or queued for the writer.
    \/ LeaseFrame(cHeld) \/ LeaseFrame(cSlot) \/ LeaseStatus(cAck)
    \/ \E i \in 1..Len(cOut) : LeaseStatus(cOut[i])

\* The acknowledgement timer fires when no status can come ("justified"), when a stall lasts long enough ("stall", one tick of the stall), or early because the BEAM was slow, which is a fault ("spurious").
Timeout(kind) ==
    /\ rCredit = "awaiting"
    /\ CASE kind = "justified" -> ~AckCanArrive /\ UNCHANGED <<faults, stallTime>>
         [] kind = "stall" -> /\ AckCanArrive /\ ~pipeOpen /\ stallTime > 0
                               /\ stallTime' = stallTime - 1 /\ UNCHANGED faults
         [] kind = "spurious" -> /\ AckCanArrive /\ pipeOpen
                                  /\ faults < MaxFaults /\ faults' = faults + 1
                                  /\ UNCHANGED stallTime
    /\ RecoverLease
    /\ UNCHANGED <<nextIntent, frontend, client, channels, ghosts>>

\* Whether a status is about the renderer's outstanding work.
Current(m) ==
    CASE m.t \in {"applied", "rejected", "refmiss"} ->
            rCredit = "awaiting" /\ LeaseFrame(m)
      [] m.t = "reqkf" ->
            \/ rCredit = "awaiting" /\ m.g = rLease.g
            \/ rCredit = "scheduled" /\ m.g = rGen
      [] OTHER -> TRUE

RecvApplied(m) ==
    IF rCredit = "awaiting" /\ LeaseFrame(m)
       THEN /\ rBase' = m.s
            /\ rGen' = m.g
            /\ rBaseIid' = rLease.iid
            /\ rLease' = NoFrame
            /\ Advance
            /\ rSucc' = NoSucc
            /\ ackMismatch' = (ackMismatch \/ m.last # rLease.iid)
            /\ UNCHANGED <<rNext, manager>>
       ELSE UNCHANGED <<renderer, manager, ackMismatch>>

RecvRejected(m) ==
    IF rCredit = "awaiting" /\ LeaseFrame(m) /\ m.last = rBase
       THEN RecoverLease
       ELSE UNCHANGED <<renderer, manager>>

RecvRefMiss(m) ==
    IF rCredit = "awaiting" /\ LeaseFrame(m) /\ m.last = rBase
       THEN LET seq == RetrySeq(rLease.s)
            IN /\ rCredit' = "scheduled"
               /\ rAttempt' = [iid |-> LatestIid(rLease.iid), seq |-> seq, kf |-> FALSE]
               /\ rLease' = NoFrame
               /\ rSucc' = NoSucc
               /\ rNext' = Max(rNext, seq + 1)
               /\ UNCHANGED <<rGen, rBase, rBaseIid, manager>>
       ELSE UNCHANGED <<renderer, manager>>

RecvRequest(m) ==
    IF ~RequestsCorrelated
       THEN ResetConnection  \* #3278: the Editor reset the renderer unconditionally
    ELSE IF rCredit = "awaiting" /\ m.g = rLease.g /\ m.last = rBase
       THEN RecoverLease
    ELSE IF rCredit = "scheduled" /\ m.g = rGen /\ m.last = rBase
       THEN StartKeyframe(LatestIid(rAttempt.iid), RetrySeq(rAttempt.seq), rGen + 1)
    ELSE UNCHANGED <<renderer, manager>>

RendererReceive ==
    /\ mToR # <<>>
    /\ mToR' = Tail(mToR)
    /\ LET m == Head(mToR) IN
         IF m.t = "applied" THEN RecvApplied(m)
         ELSE /\ CASE m.t = "rejected" -> RecvRejected(m)
                   [] m.t = "refmiss"  -> RecvRefMiss(m)
                   [] m.t = "reqkf"    -> RecvRequest(m)
                   [] m.t = "ready"    -> ResetConnection
              /\ UNCHANGED ackMismatch
    /\ UNCHANGED <<editor, frontend, client, toF, fToM, lastWritten, rewound, wrongBase, stallResets, lastRead>>

-----------------------------------------------------------------------------
(* Frontend manager *)

\* Write retained controls, then the current frame, when the pipe takes them.
ManagerWrite ==
    /\ pipeOpen
    /\ mCtl \/ mCur # NoFrame
    /\ mCtl' = FALSE
    /\ IF mCur = NoFrame
          THEN UNCHANGED <<mCur, mRepl, mAdmG, mAdmS, mMinAck, toF, mToR, lastWritten, rewound>>
          ELSE /\ toF' = Append(toF, mCur)
               /\ lastWritten' = mCur
               /\ rewound' = (rewound \/ ~(mCur.s > lastWritten.s /\ mCur.g >= lastWritten.g))
               \* OutputPressure.admitted/1 only moves the watermark forward.
               /\ IF mCur.g > mAdmG \/ (mCur.g = mAdmG /\ mCur.s > mAdmS)
                     THEN mAdmG' = mCur.g /\ mAdmS' = mCur.s
                     ELSE UNCHANGED <<mAdmG, mAdmS>>
               /\ IF mRepl # NoFrame /\ ~Follows(mRepl, mCur)
                     THEN \* require_keyframe_recovery for the successor
                          /\ mCur' = NoFrame
                          /\ mRepl' = NoFrame
                          /\ mMinAck' = Max(mMinAck, mRepl.g + 1)
                          /\ mToR' = Append(mToR, RequestKf(mRepl.g, mAppS))
                     ELSE /\ mCur' = mRepl
                          /\ mRepl' = NoFrame
                          /\ UNCHANGED <<mMinAck, mToR>>
    /\ UNCHANGED <<editor, renderer, mReady, mAppG, mAppS, pipeOpen, frontend, client, fToM,
                   wrongBase, ackMismatch, stallResets, lastRead>>

ManagerReceive ==
    /\ fToM # <<>>
    /\ fToM' = Tail(fToM)
    /\ LET m == Head(fToM) IN
         CASE m.t = "applied" ->
                 IF StaleAck(m.g, m.s)
                    THEN UNCHANGED <<mAppG, mAppS, mToR, mReady>>
                    ELSE /\ mAppG' = m.g /\ mAppS' = m.s
                         /\ mToR' = Append(mToR, m)
                         /\ UNCHANGED mReady
           [] m.t = "ready" ->
                 /\ mReady' = TRUE
                 /\ mToR' = Append(mToR, m)
                 /\ UNCHANGED <<mAppG, mAppS>>
           [] OTHER ->
                 /\ mToR' = Append(mToR, m)
                 /\ UNCHANGED <<mAppG, mAppS, mReady>>
    /\ UNCHANGED <<editor, renderer, mMinAck, mAdmG, mAdmS, mCur, mRepl, mCtl, pipeOpen,
                   frontend, client, toF, ghosts>>

-----------------------------------------------------------------------------
(* Frontend *)

\* Content validation at commit. A delta that switches a window's kind is rejected once (the follow-up noted in #3893). A keyframe starts from an empty set; #3886 seeded it from the committed snapshot instead.
ContentValid(f) ==
    \/ Shape(f.iid) = Shape(fIid)
    \/ ~fHas
    \/ f.b = 0 /\ KeyframeStartsEmpty

\* Swift drops a frame from an older generation without a status, and rejects a non-increasing frame_seq. The Go TUI drops the same frames but has no sequence check. Both reject a delta whose base is not the committed frame. The Rust client follows Swift.
Outcome(f) ==
    CASE fHas /\ f.g < fGen -> "drop"
      [] feKind \in {"macos", "rust"} /\ fHas /\ f.s <= fSeq -> "reject"
      [] f.b # 0 /\ ~(fHas /\ f.b = fSeq) -> "reject"
      [] ~ContentValid(f) -> "reject"
      [] OTHER -> "apply"

\* Publishing replaces the whole committed frame in one step. A rejection leaves the committed frame as it was.
Publish(f) ==
    /\ fHas' = TRUE /\ fGen' = f.g /\ fSeq' = f.s /\ fIid' = f.iid
    /\ fResync' = (fResync /\ f.b # 0)
    /\ wrongBase' = (wrongBase \/ (f.b # 0 /\ f.biid # fIid))
    /\ UNCHANGED <<feKind, fResyncGen>>

MarkRejected(f) ==
    /\ fResync' = TRUE /\ fResyncGen' = f.g
    /\ UNCHANGED <<feKind, fHas, fGen, fSeq, fIid, wrongBase>>

\* A Rust client that installs part of a frame before it has validated all of it: a rejected frame still moves the committed frame_seq.
RustMarkRejected(f) ==
    IF RejectPublishesNothing
       THEN MarkRejected(f)
       ELSE /\ fResync' = TRUE /\ fResyncGen' = f.g /\ fSeq' = f.s
            /\ UNCHANGED <<feKind, fHas, fGen, fIid, wrongBase>>

\* The macOS and Go frontends report the status in the same step.
Apply(f) == Publish(f) /\ fToM' = Append(fToM, Applied(f.g, f.s, f.iid))

Reject(f) == MarkRejected(f) /\ fToM' = Append(fToM, Rejected(f.g, f.s, fSeq))

FrontendReceive ==
    /\ feKind # "rust"
    /\ toF # <<>>
    /\ toF' = Tail(toF)
    /\ LET f == Head(toF) IN
         CASE Outcome(f) = "drop" -> UNCHANGED <<frontend, fToM, wrongBase>>
           [] Outcome(f) = "reject" -> Reject(f)
           [] Outcome(f) = "apply" -> Apply(f)
    /\ UNCHANGED <<editor, renderer, manager, client, mToR, lastWritten, rewound, ackMismatch, stallResets, lastRead>>

\* A frame that would apply fails for another reason: a decode failure (a retryable rejection) or a missing retained window (window_ref_miss).
FrontendFault ==
    /\ feKind # "rust"
    /\ faults < MaxFaults /\ faults' = faults + 1
    /\ toF # <<>>
    /\ toF' = Tail(toF)
    /\ LET f == Head(toF) IN
         /\ Outcome(f) = "apply"
         /\ \/ Reject(f)
            \/ /\ f.b # 0
               /\ fToM' = Append(fToM, RefMiss(f.g, f.s, fSeq))
               /\ UNCHANGED <<frontend, wrongBase>>
    /\ UNCHANGED <<nextIntent, stallTime, renderer, manager, client, mToR, lastWritten, rewound, ackMismatch, stallResets, lastRead>>

\* The user presses retry on the macOS resync overlay.
FrontendManualRetry ==
    /\ feKind = "macos"
    /\ faults < MaxFaults /\ faults' = faults + 1
    /\ fResync
    /\ fToM' = Append(fToM, RequestKf(fResyncGen, fSeq))
    /\ UNCHANGED <<nextIntent, stallTime, renderer, manager, frontend, client, toF, mToR, ghosts>>

-----------------------------------------------------------------------------
(* Rust client *)

\* The Rust frontend takes five steps where the other frontends take one. Its reader thread decodes a whole transaction into an immutable frame (ClientRead) and puts it in a slot that holds one unread frame (ClientHandoff). Its main loop takes the frame, validates the whole transaction and publishes it in one swap (ClientApply), then queues the status (ClientAcknowledge). Its writer thread writes queued messages in order (ClientWrite). The unit that crosses the slot is a whole transaction, from begin_frame to commit_frame.

\* The reader owns the slot before it reads, as the macOS reader does (#2824, #3466). It gets the slot back only when the main loop has taken the frame and finished handling it, so at most one decoded frame exists at a time, nothing is ever replaced, and a main loop that is behind shows up to the BEAM as a pipe that is not being read. findings/rust-slot-replace-or-wait.md records why. The two bug policies drop this rule: "read-ahead" reads while the slot is in use and then waits with its frame, and "drop-newest" reads and then throws its frame away.
ReaderAdmitted == cSlot = NoFrame /\ cAck = NoStatus

ClientRead ==
    /\ feKind = "rust"
    /\ toF # <<>> /\ cHeld = NoFrame
    /\ SlotPolicy = "admit" => ReaderAdmitted
    /\ toF' = Tail(toF)
    /\ cHeld' = Head(toF)
    /\ lastRead' = Head(toF)
    /\ UNCHANGED <<editor, renderer, manager, frontend, cSlot, cAck, cOut, fToM, mToR,
                   lastWritten, rewound, wrongBase, ackMismatch, stallResets>>

\* The reader puts its frame in the empty slot. A full slot must never cost the frame the reader holds, which is the newest. With AckAfterPublish = FALSE the reader reports the frame applied here, before the main loop has seen it.
ClientHandoff ==
    /\ feKind = "rust"
    /\ cHeld # NoFrame
    /\ cHeld' = NoFrame
    /\ \/ /\ cSlot = NoFrame
          /\ cSlot' = cHeld
          /\ cOut' = IF AckAfterPublish THEN cOut ELSE Append(cOut, Applied(cHeld.g, cHeld.s, cHeld.iid))
       \/ /\ cSlot # NoFrame /\ SlotPolicy = "drop-newest"
          /\ UNCHANGED <<cSlot, cOut>>
    /\ UNCHANGED <<editor, renderer, manager, frontend, cAck, channels, ghosts>>

\* The main loop takes the unread frame and decides it whole: publish it, reject it, or drop it. It takes no second frame until the status for this one is queued (cAck is empty again), which is the rule that a nested main loop never applies a frame inside another apply (#3466). A fault is a frame that would apply but fails to decode or misses a retained window.
ClientApply(fault) ==
    /\ feKind = "rust"
    /\ cSlot # NoFrame /\ cAck = NoStatus
    /\ cSlot' = NoFrame
    /\ lastRead' = IF lastRead = cSlot THEN NoFrame ELSE lastRead
    /\ LET f == cSlot IN
         CASE fault = "none" ->
                 /\ UNCHANGED faults
                 /\ (CASE Outcome(f) = "drop" -> UNCHANGED <<frontend, wrongBase, cAck>>
                       [] Outcome(f) = "reject" -> RustMarkRejected(f) /\ cAck' = Rejected(f.g, f.s, fSeq)
                       [] Outcome(f) = "apply" ->
                             /\ Publish(f)
                             /\ cAck' = IF AckAfterPublish THEN Applied(f.g, f.s, f.iid) ELSE NoStatus)
           [] fault = "reject" ->
                 /\ faults < MaxFaults /\ faults' = faults + 1
                 /\ Outcome(f) = "apply"
                 /\ RustMarkRejected(f) /\ cAck' = Rejected(f.g, f.s, fSeq)
           [] fault = "refmiss" ->
                 /\ faults < MaxFaults /\ faults' = faults + 1
                 /\ Outcome(f) = "apply" /\ f.b # 0
                 /\ cAck' = RefMiss(f.g, f.s, fSeq)
                 /\ UNCHANGED <<frontend, wrongBase>>
    /\ UNCHANGED <<nextIntent, stallTime, renderer, manager, cHeld, cOut, channels,
                   lastWritten, rewound, ackMismatch, stallResets>>

\* The status is queued after the committed model is installed, and before anything is drawn. Effects of the frame run after this step.
ClientAcknowledge ==
    /\ feKind = "rust"
    /\ cAck # NoStatus
    /\ cOut' = Append(cOut, cAck)
    /\ cAck' = NoStatus
    /\ UNCHANGED <<editor, renderer, manager, frontend, cHeld, cSlot, channels, ghosts>>

\* The writer thread writes the oldest queued message. Nothing queued is dropped or reordered, and the main loop never waits for the pipe.
ClientWrite ==
    /\ feKind = "rust"
    /\ cOut # <<>>
    /\ fToM' = Append(fToM, Head(cOut))
    /\ cOut' = Tail(cOut)
    /\ UNCHANGED <<editor, renderer, manager, frontend, cHeld, cSlot, cAck, toF, mToR, ghosts>>

-----------------------------------------------------------------------------
(* Crashes, reconnects and back-pressure *)

\* Renderer.Server crashes. rest_for_one restarts it and the Editor generation; the manager and the frontend survive. The new Editor subscribes, and the manager replays ready if it has one.
RendererRestart ==
    /\ faults < MaxFaults /\ faults' = faults + 1
    /\ IF RendererReservesContext
          THEN /\ RendererInit(ReservedGen, ReservedFloor)
               /\ mMinAck' = ReservedGen /\ mCur' = NoFrame /\ mRepl' = NoFrame
               /\ UNCHANGED <<mReady, mAdmG, mAdmS, mAppG, mAppS, mCtl, pipeOpen>>
          ELSE /\ RendererInit(1, 1)
               /\ UNCHANGED manager
    /\ mToR' = IF mReady THEN <<Ready>> ELSE <<>>
    /\ UNCHANGED <<nextIntent, stallTime, frontend, client, toF, fToM, ghosts>>

\* Everything on the BEAM side starts again against a frontend that starts again from zero and sends ready. For the Rust client this is a new connection generation: the process exits when its transport ends and the manager starts a new one, with empty retained state and ready as the first message queued for its writer. The reader, the slot and the writer queue belong to one connection, so whatever the old ones hold dies with it (findings/rust-connection-lifetime.md). With ConnectionOwned = FALSE they outlive it, and the old connection's frame and statuses are delivered into the new one.
FreshConnectionState ==
    /\ RendererInit(1, 1)
    /\ mReady' = FALSE /\ mMinAck' = 1
    /\ mAdmG' = 0 /\ mAdmS' = 0 /\ mAppG' = 0 /\ mAppS' = 0
    /\ mCur' = NoFrame /\ mRepl' = NoFrame /\ mCtl' = FALSE /\ pipeOpen' = TRUE
    /\ fHas' = FALSE /\ fGen' = 0 /\ fSeq' = 0 /\ fIid' = 0
    /\ fResync' = FALSE /\ fResyncGen' = 0
    /\ toF' = <<>> /\ mToR' = <<>>
    /\ IF feKind = "rust"
          THEN /\ fToM' = <<>>
               /\ IF ConnectionOwned
                     THEN cHeld' = NoFrame /\ cSlot' = NoFrame /\ cAck' = NoStatus /\ cOut' = <<Ready>>
                     ELSE UNCHANGED <<cHeld, cSlot, cAck>> /\ cOut' = Append(cOut, Ready)
          ELSE fToM' = <<Ready>> /\ UNCHANGED client
    /\ lastWritten' = NoFrame /\ lastRead' = NoFrame
    /\ stallTime' = 0
    /\ UNCHANGED <<nextIntent, feKind, rewound, wrongBase, ackMismatch>>

\* The 50 ms unwritable budget runs out while the reader is behind. Since #4695 controls keep waiting, and only a frame-only stall asks for recovery. Controls still wait only until the 10 s unresponsive limit (output_unresponsive_ms); that cutoff is modelled as an ordinary fault through FreshConnection, not here. Under the old rule (#4666) a retained control ended the transport, which restarted the connection.
OutputBudgetExpires ==
    /\ ~pipeOpen /\ stallTime > 0
    /\ IF mCtl
          THEN /\ ~SlowReaderIsBackPressure
               /\ stallResets' = stallResets + 1
               /\ FreshConnectionState
               /\ UNCHANGED faults
          ELSE /\ mCur # NoFrame
               /\ mCur' = NoFrame
               /\ mRepl' = NoFrame
               /\ mMinAck' = Max(mMinAck, mCur.g + 1)
               /\ mToR' = Append(mToR, RequestKf(mCur.g, mAppS))
               /\ stallTime' = stallTime - 1
               /\ UNCHANGED <<nextIntent, faults, renderer, mReady, mAdmG, mAdmS, mAppG, mAppS, mCtl, pipeOpen,
                              frontend, client, toF, fToM, ghosts>>

\* The Go TUI's manager restarts with the renderer and Editor (spawn mode, a new TUI process), or the whole BEAM restarts while macOS survives.
FreshConnection ==
    /\ faults < MaxFaults
    /\ FreshConnectionState
    /\ faults' = faults + 1
    /\ UNCHANGED stallResets

\* The manager, renderer and Editor restart in connected mode. The macOS process keeps the same pipes, its committed watermarks and its frames in flight, and it does not send ready again. A Rust client that kept its pipes across the restart would be in the same position.
MacManagerRestartAction ==
    /\ MacManagerRestart /\ feKind \in {"macos", "rust"}
    /\ faults < MaxFaults /\ faults' = faults + 1
    /\ RendererInit(1, 1)
    /\ mReady' = FALSE /\ mMinAck' = 1
    /\ mAdmG' = 0 /\ mAdmS' = 0 /\ mAppG' = 0 /\ mAppS' = 0
    /\ mCur' = NoFrame /\ mRepl' = NoFrame /\ mCtl' = FALSE
    /\ mToR' = <<>>
    /\ UNCHANGED <<nextIntent, stallTime, pipeOpen, frontend, client, toF, fToM, ghosts>>

\* A second ready on the same macOS or Rust connection. Today's macOS code cannot send one (EditorNSView's readySent guard), and the Rust client's Connection::open queues one per connection; this is a deliberate over-approximation.
DuplicateReady ==
    /\ feKind \in {"macos", "rust"}
    /\ faults < MaxFaults /\ faults' = faults + 1
    /\ IF feKind = "rust"
          THEN cOut' = Append(cOut, Ready) /\ UNCHANGED fToM
          ELSE fToM' = Append(fToM, Ready) /\ UNCHANGED cOut
    /\ UNCHANGED <<nextIntent, stallTime, renderer, manager, frontend, cHeld, cSlot, cAck, toF, mToR, ghosts>>

\* The frontend falls behind reading, so the pipe stops taking writes.
StallBegins ==
    /\ pipeOpen
    /\ faults < MaxFaults /\ faults' = faults + 1
    /\ pipeOpen' = FALSE
    /\ stallTime' = StallTicks
    /\ UNCHANGED <<nextIntent, renderer, mReady, mMinAck, mAdmG, mAdmS, mAppG, mAppS, mCur, mRepl, mCtl,
                   frontend, client, channels, ghosts>>

PipeDrains ==
    /\ ~pipeOpen
    /\ pipeOpen' = TRUE
    /\ stallTime' = 0
    /\ UNCHANGED <<nextIntent, faults, renderer, mReady, mMinAck, mAdmG, mAdmS, mAppG, mAppS, mCur, mRepl, mCtl,
                   frontend, client, channels, ghosts>>

\* A title or clipboard write arrives while the pipe is full and is retained.
RetainControl ==
    /\ ~pipeOpen /\ ~mCtl
    /\ mCtl' = TRUE
    /\ UNCHANGED <<editor, renderer, mReady, mMinAck, mAdmG, mAdmS, mAppG, mAppS, mCur, mRepl, pipeOpen,
                   frontend, client, channels, ghosts>>

-----------------------------------------------------------------------------

Next ==
    \/ NewIntent
    \/ RendererRender
    \/ RendererReceive
    \/ Timeout("justified") \/ Timeout("stall") \/ Timeout("spurious")
    \/ ManagerWrite
    \/ ManagerReceive
    \/ OutputBudgetExpires
    \/ FrontendReceive
    \/ FrontendFault
    \/ FrontendManualRetry
    \/ ClientRead
    \/ ClientHandoff
    \/ ClientApply("none") \/ ClientApply("reject") \/ ClientApply("refmiss")
    \/ ClientAcknowledge
    \/ ClientWrite
    \/ RendererRestart
    \/ FreshConnection
    \/ MacManagerRestartAction
    \/ DuplicateReady
    \/ StallBegins
    \/ PipeDrains
    \/ RetainControl

\* The steps the protocol itself takes, as opposed to faults, intents and time.
ProtocolStep ==
    \/ RendererRender
    \/ RendererReceive
    \/ Timeout("justified")
    \/ ManagerWrite
    \/ ManagerReceive
    \/ FrontendReceive
    \/ ClientRead
    \/ ClientHandoff
    \/ ClientApply("none")
    \/ ClientAcknowledge
    \/ ClientWrite
    \/ PipeDrains

\* Weak fairness on the protocol's steps taken together: while any of them can run, one eventually does. This assumes less than fairness on each step, so it can only make Progress harder to satisfy, and it is much cheaper to check.
Fairness == WF_vars(ProtocolStep)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Properties *)

\* The base the BEAM acknowledges is a frame the frontend applied, with the content the BEAM believes it has.
BaseIsApplied == ~ackMismatch

\* The frontend never applies a delta on top of content other than the base the BEAM built it against.
NoWrongBase == ~wrongBase

\* Frame identities on one connection only move forward: frame_seq strictly, generation never back (#3274).
IdentityMovesForward == ~rewound

\* Recovery terminates: every recovery starts a new generation, so a bounded run that needs more generations than its faults explain is looping.
NoRecoveryLoop == rGen <= MaxGeneration

\* A slow reader is back-pressure: a stall alone never ends the connection. Today's design holds it since #4695; the old rule fails it, which is #4666.
SlowReaderKeepsConnection == stallResets = 0

\* Restarts (which count a fault or a stall reset) are not status handling.
NoRestart == faults' = faults /\ stallResets' = stallResets
ConsumesHead == mToR # <<>> /\ mToR' = Tail(mToR) /\ NoRestart

ConsumesMatchingApplied ==
    ConsumesHead /\ Head(mToR).t = "applied" /\ rCredit = "awaiting" /\ LeaseFrame(Head(mToR))

\* Only a matching frame_applied advances the acknowledged base or returns the credit to idle.
OnlyMatchingAppliedAdvances ==
    [][ /\ (rBase' # 0 /\ <<rGen', rBase'>> # <<rGen, rBase>>) => ConsumesMatchingApplied
        /\ (rCredit = "awaiting" /\ rCredit' = "idle" /\ NoRestart) => ConsumesMatchingApplied
      ]_vars

\* A rejected, duplicate, stale, out-of-order or wrong-generation status changes nothing in the renderer (#3278).
StaleStatusIsInert ==
    [][ (ConsumesHead /\ Head(mToR).t # "ready" /\ ~Current(Head(mToR))) => UNCHANGED renderer ]_vars

\* Recovery (no acknowledged base) clears only when the keyframe's matching applied status reaches the renderer.
RecoveryClearsOnKeyframeAck ==
    [][ (rBase = 0 /\ rBase' # 0) => (ConsumesMatchingApplied /\ rLease.b = 0) ]_vars

\* Rendering always makes progress again: once faults and intents stop, the frontend shows the latest intent and the BEAM knows it.
Converged ==
    /\ rCredit = "idle"
    /\ fHas /\ fIid = nextIntent
    /\ rBaseIid = nextIntent /\ rBase = fSeq /\ rGen = fGen

Progress == <>[]Converged

\* The frame the Rust client has committed.
committed == <<fHas, fGen, fSeq, fIid>>

\* Every status the frontend has produced that the manager has not consumed yet.
StatusesInFlight ==
    {cAck} \cup {cOut[i] : i \in 1..Len(cOut)} \cup {fToM[i] : i \in 1..Len(fToM)}

\* An applied status exists only for a frame the frontend has published on this connection: the status is produced after the publish, never before it, and never carried over from an earlier connection.
AppliedMeansPublished ==
    \A m \in StatusesInFlight :
        m.t = "applied" => (fHas /\ (fGen > m.g \/ (fGen = m.g /\ fSeq >= m.s)))

\* The newest frame the Rust reader has read on this connection is held by the reader or waiting in the slot until the main loop takes it. No handoff loses it. In the design the reader owns the slot before it reads, so this and ReaderWaitsForAdmission hold because of that one guard on ClientRead; they are here so that a client without the guard fails, as bugs/rust-full-slot-drops-newest.cfg and bugs/rust-reader-reads-ahead.cfg show.
SlotKeepsNewest == lastRead = NoFrame \/ lastRead = cHeld \/ lastRead = cSlot

\* The Rust reader holds a decoded frame only while it owns the slot: the slot is empty and the main loop has finished with the frame before. So one decoded frame exists at a time and the reader never reads ahead of the main loop (#2824, #3466).
ReaderWaitsForAdmission == cHeld # NoFrame => ReaderAdmitted

\* The Rust main loop takes the unread frame without a fault and without a reconnect.
ClientTakes == feKind = "rust" /\ cSlot # NoFrame /\ cSlot' = NoFrame /\ NoRestart

\* A keyframe the client has not already passed is published whatever the retained state holds (#3886).
KeyframeAppliesFromEmpty ==
    [][ (ClientTakes /\ cSlot.b = 0 /\ ~(fHas /\ (cSlot.g < fGen \/ cSlot.s <= fSeq)))
            => committed' = <<TRUE, cSlot.g, cSlot.s, cSlot.iid>> ]_vars

\* The Rust client's committed frame changes only when the main loop publishes a whole frame that passed validation, or when the connection starts again. A stale, duplicate or wrong-generation frame, a delta on the wrong base and a rejected frame change nothing.
PublishIsWholeOrNothing ==
    [][ (feKind = "rust" /\ committed' # committed) =>
            \/ ~NoRestart
            \/ ClientTakes /\ Outcome(cSlot) = "apply" /\ committed' = <<TRUE, cSlot.g, cSlot.s, cSlot.iid>> ]_vars

TypeOK ==
    /\ rCredit \in {"idle", "scheduled", "awaiting"}
    /\ feKind \in {"macos", "tui", "rust"}
    /\ SlotPolicy \in {"admit", "read-ahead", "drop-newest"}
    /\ nextIntent \in 1..NIntents
    /\ faults \in 0..MaxFaults
=============================================================================
