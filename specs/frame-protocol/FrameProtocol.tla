---- MODULE FrameProtocol ----
(***************************************************************************)
(* First-principles formal specification of Minga's frame transaction      *)
(* protocol across the BEAM editor core and its native frontends (macOS    *)
(* Swift/Metal and Linux Rust/GTK4).                                       *)
(*                                                                         *)
(* Models the ideal semantic protocol contract (not current bugs or        *)
(* frontend exemptions):                                                   *)
(*   - Single renderer frame credit, generation-correlated ack leases, and *)
(*     context reservation across renderer restarts.                       *)
(*   - Bounded OutputPressure retention, coalescing, and pure              *)
(*     back-pressure for retained controls on slow readers.                *)
(*   - Decoupled frontend reader-slot-main-writer lifecycle with explicit  *)
(*     4-state admission ownership (free -> reader -> slot -> main) and    *)
(*     strictly monotonic frame_seq per connection across all frontends.   *)
(*   - Connected-mode BEAM Manager restart re-handshake via ResetProbe and *)
(*     epoch-tagged Ready over surviving OS pipes (for macOS connected     *)
(*     mode), alongside fresh-pipe process reconnect (:spawn mode).        *)
(*   - Scoped window_ref_miss targeted same-generation replacement and     *)
(*     keyframe fallback when the missed window is no longer present.      *)
(*   - Resource-policy terminal rejection, one-shot local adaptation       *)
(*     evidence for adapted retry, and terminal intent halting.            *)
(*                                                                         *)
(* Action-to-code mapping (BEAM / macOS Swift / Rust GTK4):                *)
(*   SubmitIntent                                                          *)
(*     BEAM: MingaEditor.render/1, MingaEditor.Renderer.Server.request/2   *)
(*   RendererRender                                                        *)
(*     BEAM: MingaEditor.Renderer.FrameHandler.render/3,                   *)
(*           MingaEditor.Renderer.State.schedule_frame/3,                  *)
(*           MingaEditor.Renderer.BufferChanges.render/3,                  *)
(*           Minga.Frontend.Adapter.GUI.encode_frame/2                     *)
(*   ManagerWriteProbe                                                     *)
(*     BEAM: Ideal connected-mode ResetProbe emission on Manager init      *)
(*           (diverges from current lib/minga_editor/frontend/manager.ex   *)
(*           and macos/Sources/Views/Editor/EditorNSView.swift)            *)
(*   ManagerWrite                                                          *)
(*     BEAM: MingaEditor.Frontend.Manager.send_frame_commands/2,           *)
(*           MingaEditor.Frontend.Manager.OutputPressure.admitted/1,       *)
(*           MingaEditor.Frontend.Emit.flush/2                             *)
(*   OutputBudgetExpires                                                   *)
(*     BEAM: MingaEditor.Frontend.Manager.OutputPressure.classify_timeout/4*)
(*           (ideal retained control stays pure back-pressure; current     *)
(*           output_pressure.ex kills transport at output_unresponsive_ms) *)
(*   PipeDrains                                                            *)
(*     BEAM: MingaEditor.Frontend.Manager.handle_info(:retry_write)        *)
(*   ClientRead                                                            *)
(*     macOS: macos/Sources/Protocol/ProtocolReader.swift (admission sem   *)
(*            acquire + readLoop frame read)                               *)
(*     Rust:  rust/minga-model/src/connection/handoff.rs Slot::acquire_read*)
(*            + rust/minga-model/src/connection/reader.rs read_frame       *)
(*   ClientHandoff                                                         *)
(*     macOS: macos/Sources/Protocol/ProtocolEventHandoff.swift            *)
(*     Rust:  rust/minga-model/src/connection/handoff.rs Slot::publish     *)
(*   ClientApply                                                           *)
(*     macOS: macos/Sources/Renderer/CommandDispatcher.swift,              *)
(*            macos/Sources/Renderer/PreparedFrameTransaction.swift        *)
(*     Rust:  rust/minga-gtk/src/app.rs (Model::handle_checked),           *)
(*            rust/minga-model/src/frame.rs Frame::validate_and_apply,     *)
(*            rust/minga-model/src/model.rs, window.rs,                    *)
(*            rust/minga-gtk/src/shell/chrome.rs, editor/authorship.rs     *)
(*   ClientAcknowledge                                                     *)
(*     macOS: CommandDispatcher defer releaseAdmission + queue status      *)
(*     Rust:  rust/minga-gtk/src/app.rs + connection/handoff.rs Drop       *)
(*   ClientWrite                                                           *)
(*     macOS: macos/Sources/Protocol/ProtocolConnection.swift +            *)
(*            ProtocolEncoder.swift                                        *)
(*     Rust:  rust/minga-model/src/connection/writer.rs                    *)
(*   ManagerReceive                                                        *)
(*     BEAM: MingaEditor.Frontend.Manager.handle_info({port, {:data, _}}), *)
(*           MingaEditor.Frontend.Manager.OutputHandler,                   *)
(*           MingaEditor.Frontend.Manager.OutputPressure.acknowledge/3     *)
(*   RendererReceive                                                       *)
(*     BEAM: MingaEditor.Renderer.Server.handle_cast/2, AckHandler,        *)
(*           RecoveryHandler, RecoveryDecision, RejectionState             *)
(*   Timeout                                                               *)
(*     BEAM: MingaEditor.Renderer.AckLease timeout / RecoveryHandler.status*)
(*   RecordAdaptation                                                      *)
(*     BEAM: MingaEditor.Renderer.State.record_adaptation/5                *)
(*   FrontendManualRetry                                                   *)
(*     macOS: macos/Sources/Recovery/RecoveryManager.swift,                *)
(*            macos/Sources/Views/Overlays/ResyncState.swift               *)
(*     Rust:  Ideal manual keyframe request UI on resync (missing in GTK)  *)
(*   ClientApply("decode_fail" / "kf_ref_miss" / "ref_miss_*" / "resource_policy") *)
(*     Environment faults during frame decode/validation (lost retained ref, *)
(*     decode corruption, resource ceiling breach)                          *)
(*   PipeStalls / EmitControl                                              *)
(*     Environment faults: full OS pipe, queued non-frame control batches  *)
(*   RendererCrash / TransportReconnect / ConnectedManagerRestart          *)
(*     BEAM: MingaEditor.Supervisor (:rest_for_one), BEAMProcessManager,   *)
(*           Renderer.State.reserve_recovery_context                       *)
(***************************************************************************)

EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
    NIntents,                    \* Maximum number of material UI intents
    ShapeChanges,                \* Set of intent IDs whose layout shape changes
    Window2Intents,              \* Set of intent IDs that include window 2
    MaxFaults,                   \* Bound on non-spurious-timeout fault injections
    MaxSpuriousTimeouts,         \* Separate bound on unprovoked ack-lease timeouts
    MaxAdaptations,              \* Bound on one-shot resource adaptation records
    StallTicks,                  \* Pipe unwritable budget ticks before drain/recovery
    MaxGeneration,               \* Finite state-space cap on recovery generation
    MaxSeq,                      \* Finite state-space cap on frame_seq
    MaxConnEpoch,                \* Finite state-space cap on connection epochs
    Frontends,                   \* Non-empty subset of {"macos", "rust"}
    ConnectedModeFrontends,      \* Subset of frontends allowing surviving-pipe BEAM restart
    RendererReservesContext,     \* TRUE: restarted Renderer reserves gen/seq from Manager
    RequestsCorrelated,          \* TRUE: BEAM checks (generation, base) on request_keyframe
    KeyframeStartsEmpty,         \* TRUE: keyframe validation ignores old committed snapshot
    SlowReaderIsBackPressure,    \* TRUE: retained control waiting never kills transport
    ConnectedRehandshake,        \* TRUE: connected BEAM restart emits ResetProbe & requires Ready
    SlotPolicy,                  \* "admit" | "drop-newest" | "read-ahead"
    AckAfterPublish,             \* TRUE: frame_applied queued only after atomic commit
    ConnectionOwned,             \* TRUE: fresh reconnect tears down reader, slot, writer queue
    RejectPublishesNothing,      \* TRUE: rejected/missed frame commits zero state fields
    CheckMonotonicSeq,           \* TRUE: frontend rejects frame_seq <= last committed seq
    DeltaRefMissUsesWindowRefMiss,\* TRUE: delta missing window ref emits window_ref_miss
    ResourcePolicyUsesTerminalDisposition, \* TRUE: resource_policy rejection uses terminal disposition
    BEAMHaltsTerminalRejection   \* TRUE: BEAM stops retrying unchanged terminally rejected intent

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
    rCredit,
    rLease,
    rTerminal,
    rAdapt,
    rHydrateWins,
    rForceAdapted,
    mReady,
    mPendingProbe,
    mMinAckGen,
    mAdmG,
    mAdmS,
    mAppG,
    mAppS,
    mCur,
    mRepl,
    mCtl,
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
    fHas,
    fGen,
    fSeq,
    fIid,
    fShape,
    fWindows,
    fResync,
    fFailedGen,
    faults,
    spuriousTimeouts,
    adaptations

vars == <<
    frontend, connEpochCounter, mConnEpoch, fConnEpoch,
    latestIid, rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit,
    rLease, rTerminal, rAdapt, rHydrateWins, rForceAdapted,
    mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
    mCur, mRepl, mCtl, pipeOpen, stallTime,
    toF, fToM, mToR,
    slotOwner, cHeld, cSlot, cPendingAck, cOut,
    fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
    faults, spuriousTimeouts, adaptations
>>

rendererVars == <<
    rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit,
    rLease, rTerminal, rAdapt, rHydrateWins, rForceAdapted
>>

frontendStateVars == <<
    fHas, fGen, fSeq, fIid, fShape, fWindows
>>

-----------------------------------------------------------------------------
(* Domain Values & Helpers                                                 *)
-----------------------------------------------------------------------------

Windows == {1, 2}

WindowSets == {{}, {1}, {2}, {1, 2}}

NoFrame == [kind |-> "none"]
NoItem == [kind |-> "none"]
NoStatus == [kind |-> "none"]
NoAdapt == [kind |-> "none"]

Max2(a, b) == IF a >= b THEN a ELSE b

IntentShape(i) ==
    IF i = 0 THEN 0
    ELSE IF i \in ShapeChanges THEN 1 ELSE 0

IntentWindows(i) ==
    IF i = 0 THEN {}
    ELSE IF i \in Window2Intents THEN {1, 2} ELSE {1}

MakeFrame(ce, g, s, b, biid, iid, hw, kf, adapted) ==
    [kind        |-> "frame",
     connEpoch   |-> ce,
     g           |-> g,
     s           |-> s,
     b           |-> b,
     biid        |-> biid,
     iid         |-> iid,
     shape       |-> IntentShape(iid),
     windows     |-> IntentWindows(iid),
     hydrateWins |-> hw,
     kf          |-> kf,
     adapted     |-> adapted]

MakeProbe(ep) ==
    [kind |-> "probe", epoch |-> ep]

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

RecoverFrameMsg(g, s) ==
    [kind |-> "recover_frame", g |-> g, s |-> s]

IsFrame(x) ==
    /\ x.kind = "frame"
    /\ x.connEpoch \in 1..MaxConnEpoch
    /\ x.g \in 1..MaxGeneration
    /\ x.s \in 1..MaxSeq
    /\ x.b \in 0..MaxSeq
    /\ x.biid \in 0..NIntents
    /\ x.iid \in 1..NIntents
    /\ x.shape \in {0, 1}
    /\ x.windows \in WindowSets
    /\ x.hydrateWins \in WindowSets
    /\ x.kf \in BOOLEAN
    /\ x.adapted \in BOOLEAN

IsItem(x) ==
    \/ IsFrame(x)
    \/ /\ x.kind = "probe"
       /\ x.epoch \in 1..MaxConnEpoch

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
    \/ /\ m.kind = "recover_frame"
       /\ m.g \in 1..MaxGeneration
       /\ m.s \in 1..MaxSeq

IsAdapt(a) ==
    /\ a.kind = "adapt"
    /\ a.g \in 1..MaxGeneration
    /\ a.s \in 1..MaxSeq
    /\ a.iid \in 1..NIntents

SeqOf(seq, Pred(_)) ==
    \A i \in 1..Len(seq) : Pred(seq[i])

FrameInSeq(seq, f) ==
    \E i \in 1..Len(seq) : seq[i] = f

StatusForFrame(m, g, s) ==
    /\ m.kind \in {"applied", "rejected", "ref_miss", "recover_frame"}
    /\ m.g = g
    /\ m.s = s

StatusForFrameInSeq(seq, g, s) ==
    \E i \in 1..Len(seq) : StatusForFrame(seq[i], g, s)

HasStatusForFrame(g, s) ==
    \/ (cPendingAck # NoStatus /\ StatusForFrame(cPendingAck, g, s))
    \/ StatusForFrameInSeq(cOut, g, s)
    \/ StatusForFrameInSeq(fToM, g, s)
    \/ StatusForFrameInSeq(mToR, g, s)

ManagerStaleAck(g, s) ==
    \/ g < mMinAckGen
    \/ g > mAdmG
    \/ (g = mAdmG /\ s > mAdmS)
    \/ g < mAppG
    \/ (g = mAppG /\ s <= mAppS)

RendererMatchesLease(msg) ==
    /\ rCredit = "awaiting"
    /\ msg.g = rGen
    /\ msg.s = rLease.s

RendererMatchesBase(msg) ==
    /\ RendererMatchesLease(msg)
    /\ msg.base >= rBase
    /\ msg.base < msg.s

IsStaleForRenderer(msg) ==
    CASE msg.kind = "applied" ->
            ~RendererMatchesLease(msg)
      [] msg.kind = "rejected" ->
            ~RendererMatchesBase(msg)
      [] msg.kind = "ref_miss" ->
            ~RendererMatchesBase(msg)
      [] msg.kind = "req_kf" ->
            ~(rGen > 0 /\ msg.g = rGen /\ msg.base = rBase)
      [] msg.kind = "recover_frame" ->
            ~RendererMatchesLease(msg)
      [] OTHER -> TRUE

NextLeaseMatches(msg) ==
    \/ msg.kind \in {"applied", "recover_frame"} /\ RendererMatchesLease(msg)
    \/ msg.kind \in {"rejected", "ref_miss"} /\ RendererMatchesBase(msg)
    \/ msg.kind = "req_kf" /\ rGen > 0 /\ (IF RequestsCorrelated THEN (msg.g = rGen /\ msg.base = rBase) ELSE TRUE)

FrontendCommittedAtLeast(ce, g, s) ==
    /\ fConnEpoch = ce
    /\ fHas
    /\ (fGen > g \/ (fGen = g /\ fSeq >= s))

LeaseInPipeline(f) ==
    \/ mCur = f
    \/ mRepl = f
    \/ FrameInSeq(toF, f)
    \/ cHeld = f
    \/ cSlot = f
    \/ FrontendCommittedAtLeast(f.connEpoch, f.g, f.s)
    \/ HasStatusForFrame(f.g, f.s)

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
    /\ rTerminal \in 0..NIntents
    /\ (rAdapt = NoAdapt \/ IsAdapt(rAdapt))
    /\ rHydrateWins \in WindowSets
    /\ rForceAdapted \in BOOLEAN
    /\ mReady \in BOOLEAN
    /\ mPendingProbe \in 0..MaxConnEpoch
    /\ mMinAckGen \in 0..MaxGeneration
    /\ mAdmG \in 0..MaxGeneration
    /\ mAdmS \in 0..MaxSeq
    /\ mAppG \in 0..MaxGeneration
    /\ mAppS \in 0..MaxSeq
    /\ (mCur = NoFrame \/ IsFrame(mCur))
    /\ (mRepl = NoFrame \/ IsFrame(mRepl))
    /\ mCtl \in BOOLEAN
    /\ pipeOpen \in BOOLEAN
    /\ stallTime \in 0..StallTicks
    /\ SeqOf(toF, IsItem)
    /\ SeqOf(fToM, IsStatus)
    /\ SeqOf(mToR, IsStatus)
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
    /\ rTerminal = 0
    /\ rAdapt = NoAdapt
    /\ rHydrateWins = {}
    /\ rForceAdapted = FALSE
    /\ mReady = FALSE
    /\ mPendingProbe = 0
    /\ mMinAckGen = 0
    /\ mAdmG = 0
    /\ mAdmS = 0
    /\ mAppG = 0
    /\ mAppS = 0
    /\ mCur = NoFrame
    /\ mRepl = NoFrame
    /\ mCtl = FALSE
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

-----------------------------------------------------------------------------
(* Shared Recovery / Reset Primitives                                      *)
-----------------------------------------------------------------------------

ReserveAndClearRenderer(newGen, newSeq, forceAdapted) ==
    /\ rGen' = newGen
    /\ rNextSeq' = newSeq
    /\ rBase' = 0
    /\ rBaseIid' = 0
    /\ rNeedKf' = (latestIid > 0 \/ forceAdapted)
    /\ rCredit' = "idle"
    /\ rLease' = NoFrame
    /\ rHydrateWins' = {}
    /\ rForceAdapted' = forceAdapted
    /\ rAdapt' = NoAdapt

ScheduleRetryKeyframe(forceAdapted) ==
    /\ rGen < MaxGeneration
    /\ LET floorGen == Max2(rGen, Max2(mMinAckGen, Max2(mAdmG, mAppG)))
           nextGen == floorGen + 1
           nextSeq == Max2(rNextSeq, Max2(mAdmS, mAppS) + 1)
       IN /\ nextGen <= MaxGeneration
          /\ nextSeq <= MaxSeq
          /\ ReserveAndClearRenderer(nextGen, nextSeq, forceAdapted)
          /\ mMinAckGen' = nextGen
          /\ mCur' = NoFrame
          /\ mRepl' = NoFrame

ResetManagerCommon(newEpoch, probeEpoch) ==
    /\ mConnEpoch' = newEpoch
    /\ mReady' = FALSE
    /\ mPendingProbe' = probeEpoch
    /\ mMinAckGen' = 0
    /\ mAdmG' = 0
    /\ mAdmS' = 0
    /\ mAppG' = 0
    /\ mAppS' = 0
    /\ mCur' = NoFrame
    /\ mRepl' = NoFrame
    /\ mCtl' = FALSE

ResetRendererOnReconnect ==
    /\ rGen' = 0
    /\ rBase' = 0
    /\ rBaseIid' = 0
    /\ rNextSeq' = 0
    /\ rNeedKf' = FALSE
    /\ rCredit' = "idle"
    /\ rLease' = NoFrame
    /\ rTerminal' = 0
    /\ rAdapt' = NoAdapt
    /\ rHydrateWins' = {}
    /\ rForceAdapted' = FALSE

ResetFrontendState ==
    /\ fHas' = FALSE
    /\ fGen' = 0
    /\ fSeq' = 0
    /\ fIid' = 0
    /\ fShape' = 0
    /\ fWindows' = {}
    /\ fResync' = FALSE
    /\ fFailedGen' = 0

-----------------------------------------------------------------------------
(* Editor / BEAM Renderer & Frontend Manager Actions                       *)
-----------------------------------------------------------------------------

SubmitIntent ==
    /\ latestIid < NIntents
    /\ latestIid' = latestIid + 1
    /\ rTerminal' = 0
    /\ rAdapt' = NoAdapt
    /\ rForceAdapted' = FALSE
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease, rHydrateWins,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, mCtl, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

RendererNeedsWork ==
    /\ rCredit = "idle"
    /\ mReady
    /\ rGen > 0
    /\ mPendingProbe = 0
    /\ latestIid > 0
    /\ rNextSeq <= MaxSeq
    /\ (rTerminal = 0 \/ latestIid # rTerminal)
    /\ (rNeedKf \/ rHydrateWins # {} \/ rForceAdapted \/ latestIid > rBaseIid)

RendererRender ==
    /\ RendererNeedsWork
    /\ LET isKf == \/ rNeedKf
                   \/ rBase = 0
                   \/ rForceAdapted
                   \/ (latestIid \in ShapeChanges /\ rBaseIid # latestIid)
           b == IF isKf THEN 0 ELSE rBase
           biid == IF isKf THEN 0 ELSE rBaseIid
           hw == IF isKf THEN {} ELSE rHydrateWins
           f == MakeFrame(mConnEpoch, rGen, rNextSeq, b, biid, latestIid, hw, isKf, rForceAdapted)
       IN /\ rCredit' = "awaiting"
          /\ rLease' = f
          /\ rNextSeq' = rNextSeq + 1
          /\ rForceAdapted' = FALSE
          /\ IF mCur = NoFrame
             THEN /\ mCur' = f
                  /\ mRepl' = mRepl
             ELSE /\ mCur' = mCur
                  /\ mRepl' = f
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNeedKf, rTerminal, rAdapt, rHydrateWins,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCtl, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

ManagerWriteProbe ==
    /\ pipeOpen
    /\ mPendingProbe > 0
    /\ toF' = Append(toF, MakeProbe(mPendingProbe))
    /\ mPendingProbe' = 0
    /\ mCtl' = FALSE
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mCur, mRepl,
                 pipeOpen, stallTime, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

ManagerWrite ==
    /\ pipeOpen
    /\ mReady
    /\ mPendingProbe = 0
    /\ ~mCtl
    /\ mCur # NoFrame
    /\ IF mCur.g < mMinAckGen
       THEN /\ mCur' = mRepl
            /\ mRepl' = NoFrame
            /\ UNCHANGED <<mAdmG, mAdmS, toF>>
       ELSE /\ toF' = Append(toF, mCur)
            /\ mAdmG' = Max2(mAdmG, mCur.g)
            /\ mAdmS' = IF mCur.g > mAdmG THEN mCur.s
                        ELSE IF mCur.g = mAdmG THEN Max2(mAdmS, mCur.s)
                        ELSE mAdmS
            /\ mCur' = mRepl
            /\ mRepl' = NoFrame
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAppG, mAppS, mCtl,
                 pipeOpen, stallTime, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

OutputBudgetExpires ==
    /\ ~pipeOpen
    /\ mReady
    /\ stallTime > 0
    /\ (mCtl \/ mCur # NoFrame)
    /\ IF mCtl
       THEN IF SlowReaderIsBackPressure
            THEN /\ stallTime' = stallTime - 1
                 /\ UNCHANGED <<connEpochCounter, mConnEpoch, mReady, mPendingProbe,
                                mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mCur, mRepl, mCtl,
                                toF, fToM, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                                rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                                rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                                fConnEpoch, fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                                pipeOpen>>
            ELSE IF stallTime = 1
            THEN \* Old #4666 / current output_unresponsive_ms transport kill
                 /\ connEpochCounter < MaxConnEpoch
                 /\ LET newEp == connEpochCounter + 1
                    IN /\ connEpochCounter' = newEp
                       /\ ResetManagerCommon(newEp, 0)
                       /\ ResetRendererOnReconnect
                       /\ mToR' = <<>>
                       /\ toF' = <<>>
                       /\ fToM' = <<>>
                       /\ pipeOpen' = TRUE
                       /\ stallTime' = StallTicks
                       /\ IF ConnectionOwned
                          THEN /\ fConnEpoch' = newEp
                               /\ slotOwner' = "free"
                               /\ cHeld' = NoItem
                               /\ cSlot' = NoItem
                               /\ cPendingAck' = NoStatus
                               /\ cOut' = <<ReadyMsg(newEp)>>
                               /\ ResetFrontendState
                          ELSE UNCHANGED <<fConnEpoch, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                                           fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen>>
            ELSE /\ stallTime' = stallTime - 1
                 /\ UNCHANGED <<connEpochCounter, mConnEpoch, mReady, mPendingProbe,
                                mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mCur, mRepl, mCtl,
                                toF, fToM, mToR, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                                rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                                rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                                fConnEpoch, fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                                pipeOpen>>
       ELSE \* Frame-only back-pressure budget drops un-admitted frames and asks for keyframe
            /\ stallTime' = stallTime - 1
            /\ mCur' = NoFrame
            /\ mRepl' = NoFrame
            /\ mMinAckGen' = Max2(mMinAckGen, mCur.g + 1)
            /\ mToR' = Append(mToR, RecoverFrameMsg(mCur.g, mCur.s))
            /\ UNCHANGED <<connEpochCounter, mConnEpoch, mReady, mPendingProbe,
                           mAdmG, mAdmS, mAppG, mAppS, mCtl, pipeOpen, toF, fToM,
                           slotOwner, cHeld, cSlot, cPendingAck, cOut,
                           rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                           rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                           fConnEpoch, fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen>>
    /\ UNCHANGED <<frontend, latestIid, faults, spuriousTimeouts, adaptations>>

PipeDrains ==
    /\ ~pipeOpen
    /\ pipeOpen' = TRUE
    /\ stallTime' = StallTicks
    /\ mCtl' = FALSE
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS, mCur, mRepl,
                 toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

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
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, mCtl, pipeOpen, stallTime, fToM, mToR,
                 cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

ClientHandoff ==
    /\ cHeld # NoItem
    /\ IF SlotPolicy = "drop-newest"
       THEN IF slotOwner = "free"
            THEN /\ cSlot' = cHeld
                 /\ cHeld' = NoItem
                 /\ slotOwner' = "slot"
                 /\ cOut' = IF ~AckAfterPublish /\ cHeld.kind = "frame"
                            THEN Append(cOut, AppliedMsg(cHeld.g, cHeld.s))
                            ELSE cOut
            ELSE \* Bounded try_send drops newest frame while slot is busy!
                 /\ cHeld' = NoItem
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
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, mCtl, pipeOpen, stallTime, toF, fToM, mToR,
                 cPendingAck,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

ApplyRejectWith(item, reason, disp, setsResync) ==
    /\ cPendingAck' = RejectedMsg(item.g, item.s, fSeq, reason, disp)
    /\ fResync' = IF setsResync THEN TRUE ELSE fResync
    /\ fFailedGen' = IF setsResync THEN item.g ELSE fFailedGen
    /\ IF RejectPublishesNothing
       THEN UNCHANGED frontendStateVars
       ELSE /\ fSeq' = item.s
            /\ UNCHANGED <<fHas, fGen, fIid, fShape, fWindows>>

ApplyCleanFrame(item) ==
    /\ fHas' = TRUE
    /\ fGen' = item.g
    /\ fSeq' = item.s
    /\ fIid' = item.iid
    /\ fShape' = item.shape
    /\ fWindows' = item.windows
    /\ fResync' = FALSE
    /\ fFailedGen' = 0
    /\ cPendingAck' = AppliedMsg(item.g, item.s)

ApplyFrameOutcome(item, faultKind) ==
    IF item.connEpoch # fConnEpoch
    THEN \* Frame from an expired connection epoch dropped before apply
         /\ cPendingAck' = NoStatus
         /\ UNCHANGED <<frontendStateVars, fResync, fFailedGen>>
    ELSE IF CheckMonotonicSeq /\ fHas /\ (item.g < fGen \/ item.s <= fSeq)
    THEN ApplyRejectWith(item, "non_increasing_frame_seq", "retryable", TRUE)
    ELSE IF item.kf
    THEN \* Keyframe path
         IF ~KeyframeStartsEmpty /\ fHas /\ fShape # item.shape
         THEN ApplyRejectWith(item, "missing_window_reference", "retryable", TRUE)
         ELSE CASE faultKind = "decode_fail" ->
                ApplyRejectWith(item, "decode_failure", "retryable", TRUE)
              [] faultKind = "kf_ref_miss" ->
                ApplyRejectWith(item, "missing_window_reference", "retryable", TRUE)
              [] faultKind = "resource_policy" ->
                ApplyRejectWith(item, "resource_policy",
                                IF ResourcePolicyUsesTerminalDisposition THEN "terminal" ELSE "retryable",
                                FALSE)
              [] OTHER ->
                ApplyCleanFrame(item)
    ELSE \* Delta / targeted replacement path
         IF ~fHas \/ item.g < fGen \/ item.b # fSeq \/ item.biid # fIid
         THEN ApplyRejectWith(item, "base_sequence_mismatch", "retryable", TRUE)
         ELSE IF faultKind \in {"ref_miss_1", "ref_miss_2"}
         THEN LET wid == IF faultKind = "ref_miss_1" THEN 1 ELSE 2
              IN IF DeltaRefMissUsesWindowRefMiss
                 THEN /\ cPendingAck' = RefMissMsg(item.g, item.s, fSeq, wid)
                      /\ fResync' = fResync
                      /\ fFailedGen' = fFailedGen
                      /\ IF RejectPublishesNothing
                         THEN UNCHANGED frontendStateVars
                         ELSE /\ fSeq' = item.s
                              /\ UNCHANGED <<fHas, fGen, fIid, fShape, fWindows>>
                 ELSE ApplyRejectWith(item, "missing_window_reference", "retryable", TRUE)
         ELSE CASE faultKind = "decode_fail" ->
                ApplyRejectWith(item, "decode_failure", "retryable", TRUE)
              [] faultKind = "resource_policy" ->
                ApplyRejectWith(item, "resource_policy",
                                IF ResourcePolicyUsesTerminalDisposition THEN "terminal" ELSE "retryable",
                                FALSE)
              [] OTHER ->
                ApplyCleanFrame(item)

ClientApply(faultKind) ==
    /\ slotOwner = "slot"
    /\ cSlot # NoItem
    /\ cPendingAck = NoStatus
    /\ IF faultKind = "none"
       THEN faults' = faults
       ELSE /\ cSlot.kind = "frame"
            /\ cSlot.connEpoch = fConnEpoch
            /\ ~(CheckMonotonicSeq /\ fHas /\ (cSlot.g < fGen \/ cSlot.s <= fSeq))
            /\ faults < MaxFaults
            /\ (faultKind = "kf_ref_miss" => cSlot.kf)
            /\ (faultKind \in {"ref_miss_1", "ref_miss_2"} =>
                  LET wid == IF faultKind = "ref_miss_1" THEN 1 ELSE 2
                  IN /\ ~cSlot.kf
                     /\ fHas /\ cSlot.g = fGen /\ cSlot.b = fSeq /\ cSlot.biid = fIid
                     /\ wid \in (cSlot.windows \ cSlot.hydrateWins))
            /\ (faultKind = "resource_policy" => (~cSlot.adapted /\ (cSlot.kf \/ (fHas /\ cSlot.g = fGen /\ cSlot.b = fSeq))))
            /\ faults' = faults + 1
    /\ slotOwner' = "main"
    /\ cSlot' = NoItem
    /\ IF cSlot.kind = "probe"
       THEN /\ fConnEpoch' = cSlot.epoch
            /\ ResetFrontendState
            /\ cPendingAck' = ReadyMsg(cSlot.epoch)
       ELSE /\ UNCHANGED fConnEpoch
            /\ ApplyFrameOutcome(cSlot, faultKind)
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, mCtl, pipeOpen, stallTime, toF, fToM, mToR,
                 cHeld, cOut, spuriousTimeouts, adaptations>>

ClientAcknowledge ==
    /\ slotOwner = "main"
    /\ slotOwner' = "free"
    /\ IF cPendingAck = NoStatus
       THEN cOut' = cOut
       ELSE IF cPendingAck.kind = "applied" /\ ~AckAfterPublish
            THEN cOut' = cOut  \* already emitted prematurely on handoff
            ELSE cOut' = Append(cOut, cPendingAck)
    /\ cPendingAck' = NoStatus
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, mCtl, pipeOpen, stallTime, toF, fToM, mToR,
                 cHeld, cSlot,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

ClientWrite ==
    /\ cOut # <<>>
    /\ fToM' = Append(fToM, Head(cOut))
    /\ cOut' = Tail(cOut)
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, mCtl, pipeOpen, stallTime, toF, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

-----------------------------------------------------------------------------
(* BEAM Manager & Renderer Receive Actions                                 *)
-----------------------------------------------------------------------------

ManagerReceive ==
    /\ fToM # <<>>
    /\ LET msg == Head(fToM)
       IN /\ fToM' = Tail(fToM)
          /\ IF msg.kind = "ready"
             THEN IF ~mReady /\ msg.epoch = mConnEpoch
                  THEN /\ mReady' = TRUE
                       /\ mPendingProbe' = 0
                       /\ rGen' = Max2(rGen, 1)
                       /\ rNextSeq' = Max2(rNextSeq, 1)
                       /\ rNeedKf' = (latestIid > 0)
                       /\ UNCHANGED <<mAppG, mAppS, mToR, rBase, rBaseIid, rCredit, rLease,
                                      rTerminal, rAdapt, rHydrateWins, rForceAdapted>>
                  ELSE UNCHANGED <<mReady, mPendingProbe, mAppG, mAppS, mToR, rendererVars>>
             ELSE IF ~mReady
             THEN \* Drop pre-ready frame statuses while Manager awaits epoch Ready handshake
                  UNCHANGED <<mReady, mPendingProbe, mAppG, mAppS, mToR, rendererVars>>
             ELSE IF msg.kind = "applied"
             THEN IF ManagerStaleAck(msg.g, msg.s)
                  THEN UNCHANGED <<mReady, mPendingProbe, mAppG, mAppS, mToR, rendererVars>>
                  ELSE /\ mAppG' = msg.g
                       /\ mAppS' = msg.s
                       /\ mToR' = Append(mToR, msg)
                       /\ UNCHANGED <<mReady, mPendingProbe, rendererVars>>
             ELSE /\ mToR' = Append(mToR, msg)
                  /\ UNCHANGED <<mReady, mPendingProbe, mAppG, mAppS, rendererVars>>
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 mMinAckGen, mAdmG, mAdmS, mCur, mRepl, mCtl, pipeOpen, stallTime,
                 toF, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

HandleRejection(msg) ==
    IF ~RendererMatchesBase(msg)
    THEN UNCHANGED <<rendererVars, mMinAckGen, mCur, mRepl>>
    ELSE IF rAdapt # NoAdapt /\ rAdapt.g = msg.g /\ rAdapt.s = msg.s /\ msg.reason = "resource_policy"
    THEN \* One-shot adapted retry consumes adaptation evidence and emits one fresh adapted keyframe
         /\ ScheduleRetryKeyframe(TRUE)
         /\ rTerminal' = 0
    ELSE IF (msg.reason = "resource_policy" \/ msg.disp = "terminal") /\ BEAMHaltsTerminalRejection
    THEN /\ rCredit' = "idle"
         /\ rLease' = NoFrame
         /\ rTerminal' = rLease.iid
         /\ rAdapt' = NoAdapt
         /\ rHydrateWins' = {}
         /\ rForceAdapted' = FALSE
         /\ UNCHANGED <<rGen, rBase, rBaseIid, rNextSeq, rNeedKf, mMinAckGen, mCur, mRepl>>
    ELSE /\ ScheduleRetryKeyframe(FALSE)
         /\ rTerminal' = rTerminal

HandleRefMiss(msg) ==
    IF ~RendererMatchesBase(msg)
    THEN UNCHANGED <<rendererVars, mMinAckGen, mCur, mRepl>>
    ELSE IF msg.wid \in IntentWindows(latestIid) /\ ~rNeedKf /\ rBase > 0
    THEN \* Targeted same-generation replacement
         /\ rCredit' = "idle"
         /\ rLease' = NoFrame
         /\ rHydrateWins' = rHydrateWins \cup {msg.wid}
         /\ UNCHANGED <<rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rTerminal, rAdapt, rForceAdapted,
                        mMinAckGen, mCur, mRepl>>
    ELSE \* Window retired or keyframe needed -> fall back to full keyframe recovery
         /\ ScheduleRetryKeyframe(FALSE)
         /\ rTerminal' = rTerminal

HandleRequestKf(msg) ==
    LET matches == IF RequestsCorrelated
                   THEN (rGen > 0 /\ msg.g = rGen /\ msg.base = rBase)
                   ELSE TRUE
    IN IF matches
       THEN /\ ScheduleRetryKeyframe(FALSE)
            /\ rTerminal' = 0
       ELSE UNCHANGED <<rendererVars, mMinAckGen, mCur, mRepl>>

RendererReceive ==
    /\ mToR # <<>>
    /\ LET msg == Head(mToR)
       IN /\ mToR' = Tail(mToR)
          /\ CASE msg.kind = "applied" ->
                IF RendererMatchesLease(msg)
                THEN /\ rCredit' = "idle"
                     /\ rBase' = rLease.s
                     /\ rBaseIid' = rLease.iid
                     /\ rNeedKf' = FALSE
                     /\ rHydrateWins' = {}
                     /\ rAdapt' = NoAdapt
                     /\ rLease' = NoFrame
                     /\ UNCHANGED <<rGen, rNextSeq, rTerminal, rForceAdapted,
                                    mMinAckGen, mCur, mRepl>>
                ELSE UNCHANGED <<rendererVars, mMinAckGen, mCur, mRepl>>
             [] msg.kind = "rejected" ->
                HandleRejection(msg)
             [] msg.kind = "ref_miss" ->
                HandleRefMiss(msg)
             [] msg.kind = "req_kf" ->
                HandleRequestKf(msg)
             [] msg.kind = "recover_frame" ->
                IF RendererMatchesLease(msg)
                THEN /\ ScheduleRetryKeyframe(FALSE)
                     /\ rTerminal' = rTerminal
                ELSE UNCHANGED <<rendererVars, mMinAckGen, mCur, mRepl>>
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 mReady, mAdmG, mAdmS, mAppG, mAppS, mPendingProbe, mCtl,
                 pipeOpen, stallTime, toF, fToM,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

-----------------------------------------------------------------------------
(* Timeouts, Adaptation Evidence & Environment Faults                      *)
-----------------------------------------------------------------------------

Timeout(kind) ==
    /\ rCredit = "awaiting"
    /\ mReady
    /\ rGen < MaxGeneration
    /\ IF kind = "justified"
       THEN /\ ~LeaseInPipeline(rLease)
            /\ spuriousTimeouts' = spuriousTimeouts
       ELSE /\ kind = "spurious"
            /\ spuriousTimeouts < MaxSpuriousTimeouts
            /\ spuriousTimeouts' = spuriousTimeouts + 1
    /\ ScheduleRetryKeyframe(FALSE)
    /\ rTerminal' = rTerminal
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 mReady, mPendingProbe, mAdmG, mAdmS, mAppG, mAppS, mCtl,
                 pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, adaptations>>

RecordAdaptation ==
    /\ adaptations < MaxAdaptations
    /\ faults < MaxFaults
    /\ rCredit = "awaiting"
    /\ ~rLease.adapted
    /\ rAdapt = NoAdapt
    /\ rAdapt' = [kind |-> "adapt", g |-> rGen, s |-> rLease.s, iid |-> rLease.iid]
    /\ adaptations' = adaptations + 1
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, mCtl, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts>>

FrontendManualRetry ==
    /\ faults < MaxFaults
    /\ fResync
    /\ cOut' = Append(cOut, ReqKfMsg(IF fFailedGen > 0 THEN fFailedGen ELSE fGen, fSeq))
    /\ faults' = faults + 1
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, mCtl, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations>>

(* WindowCacheEvict removed: delta window_ref_miss is modeled directly in ClientApply *)

PipeStalls ==
    /\ faults < MaxFaults
    /\ pipeOpen
    /\ mReady
    /\ pipeOpen' = FALSE
    /\ stallTime' = StallTicks
    /\ faults' = faults + 1
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, mCtl, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations>>

EmitControl ==
    /\ ~pipeOpen
    /\ mReady
    /\ ~mCtl
    /\ stallTime > 0
    /\ mCtl' = TRUE
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 rGen, rBase, rBaseIid, rNextSeq, rNeedKf, rCredit, rLease,
                 rTerminal, rAdapt, rHydrateWins, rForceAdapted,
                 mReady, mPendingProbe, mMinAckGen, mAdmG, mAdmS, mAppG, mAppS,
                 mCur, mRepl, pipeOpen, stallTime, toF, fToM, mToR,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 faults, spuriousTimeouts, adaptations>>

RendererCrash ==
    /\ faults < MaxFaults
    /\ mReady
    /\ mAdmG < MaxGeneration
    /\ mAdmS < MaxSeq
    /\ faults' = faults + 1
    /\ IF RendererReservesContext
       THEN LET floorGen == Max2(mMinAckGen, Max2(mAdmG, mAppG))
                nextGen == floorGen + 1
                nextSeq == Max2(mAdmS, mAppS) + 1
            IN /\ nextGen < MaxGeneration
               /\ nextSeq <= MaxSeq
               /\ ReserveAndClearRenderer(nextGen, nextSeq, FALSE)
               /\ mMinAckGen' = nextGen
               /\ mCur' = NoFrame
               /\ mRepl' = NoFrame
       ELSE /\ ReserveAndClearRenderer(1, 1, FALSE)
            /\ UNCHANGED <<mMinAckGen, mCur, mRepl>>
    /\ mToR' = <<>>
    /\ rTerminal' = 0
    /\ UNCHANGED <<frontend, connEpochCounter, mConnEpoch, fConnEpoch, latestIid,
                 mReady, mPendingProbe, mAdmG, mAdmS, mAppG, mAppS, mCtl,
                 pipeOpen, stallTime, toF, fToM,
                 slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations>>

TransportReconnect ==
    /\ faults < MaxFaults
    /\ connEpochCounter < MaxConnEpoch
    /\ faults' = faults + 1
    /\ LET newEp == connEpochCounter + 1
       IN /\ connEpochCounter' = newEp
          /\ ResetManagerCommon(newEp, 0)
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
    /\ UNCHANGED <<frontend, latestIid, spuriousTimeouts, adaptations>>

ConnectedManagerRestart ==
    /\ frontend \in ConnectedModeFrontends
    /\ faults < MaxFaults
    /\ connEpochCounter < MaxConnEpoch
    /\ faults' = faults + 1
    /\ LET newEp == connEpochCounter + 1
           probe == IF ConnectedRehandshake THEN newEp ELSE 0
       IN /\ connEpochCounter' = newEp
          /\ ResetManagerCommon(newEp, probe)
          /\ ResetRendererOnReconnect
          /\ mToR' = <<>>
    /\ UNCHANGED <<frontend, fConnEpoch, latestIid, pipeOpen, stallTime,
                 toF, fToM, slotOwner, cHeld, cSlot, cPendingAck, cOut,
                 fHas, fGen, fSeq, fIid, fShape, fWindows, fResync, fFailedGen,
                 spuriousTimeouts, adaptations>>

-----------------------------------------------------------------------------
(* Next-State Relation & Fairness                                          *)
-----------------------------------------------------------------------------

Next ==
    \/ SubmitIntent
    \/ RendererRender
    \/ ManagerWriteProbe
    \/ ManagerWrite
    \/ OutputBudgetExpires
    \/ PipeDrains
    \/ ClientRead
    \/ ClientHandoff
    \/ ClientApply("none")
    \/ ClientApply("decode_fail")
    \/ ClientApply("kf_ref_miss")
    \/ ClientApply("ref_miss_1")
    \/ ClientApply("ref_miss_2")
    \/ ClientApply("resource_policy")
    \/ ClientAcknowledge
    \/ ClientWrite
    \/ ManagerReceive
    \/ RendererReceive
    \/ Timeout("justified")
    \/ Timeout("spurious")
    \/ RecordAdaptation
    \/ FrontendManualRetry
    \/ PipeStalls
    \/ EmitControl
    \/ RendererCrash
    \/ TransportReconnect
    \/ ConnectedManagerRestart

Fairness ==
    /\ WF_vars(RendererRender)
    /\ WF_vars(ManagerWriteProbe)
    /\ WF_vars(ManagerWrite)
    /\ WF_vars(PipeDrains)
    /\ WF_vars(ClientRead)
    /\ WF_vars(ClientHandoff)
    /\ WF_vars(ClientApply("none"))
    /\ WF_vars(ClientAcknowledge)
    /\ WF_vars(ClientWrite)
    /\ WF_vars(ManagerReceive)
    /\ WF_vars(RendererReceive)
    /\ WF_vars(Timeout("justified"))

Spec == Init /\ [][Next]_vars /\ Fairness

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
    m.kind = "applied" =>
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

SlotKeepsNewest ==
    (rCredit = "awaiting" /\ mReady /\ fConnEpoch = mConnEpoch /\ rGen = mAdmG
     /\ rLease # mCur /\ rLease # mRepl) =>
        \/ FrameInSeq(toF, rLease)
        \/ cHeld = rLease
        \/ cSlot = rLease
        \/ FrontendCommittedAtLeast(rLease.connEpoch, rLease.g, rLease.s)
        \/ HasStatusForFrame(rLease.g, rLease.s)

ResourcePolicyIsTerminal ==
    /\ (cPendingAck # NoStatus /\ cPendingAck.kind = "rejected" /\ cPendingAck.reason = "resource_policy")
         => cPendingAck.disp # "retryable"
    /\ \A i \in 1..Len(cOut) :
         (cOut[i].kind = "rejected" /\ cOut[i].reason = "resource_policy") => cOut[i].disp # "retryable"
    /\ \A i \in 1..Len(fToM) :
         (fToM[i].kind = "rejected" /\ fToM[i].reason = "resource_policy") => fToM[i].disp # "retryable"
    /\ \A i \in 1..Len(mToR) :
         (mToR[i].kind = "rejected" /\ mToR[i].reason = "resource_policy") => mToR[i].disp # "retryable"

AdaptedRetryBounded ==
    /\ (rAdapt # NoAdapt => (rAdapt.g <= rGen))
    /\ (rForceAdapted => (rAdapt = NoAdapt /\ rNeedKf))

-----------------------------------------------------------------------------
(* Action & Temporal Properties                                              *)
-----------------------------------------------------------------------------

NoWrongBase ==
    [][ (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
         /\ fConnEpoch' = fConnEpoch /\ cPendingAck'.kind = "applied" /\ ~cSlot.kf)
        => (fHas /\ cSlot.g = fGen /\ cSlot.b = fSeq /\ cSlot.biid = fIid)
    ]_vars

MonotonicCommitSeq ==
    [][ (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
         /\ fConnEpoch' = fConnEpoch /\ fSeq' # fSeq /\ fHas)
        => (fGen' >= fGen /\ fSeq' > fSeq)
    ]_vars

IdentityMovesForward ==
    [][ /\ ( (Len(toF') = Len(toF) + 1 /\ toF' = Append(toF, toF'[Len(toF')])
              /\ toF'[Len(toF')].kind = "frame" /\ mConnEpoch' = mConnEpoch /\ mAdmG > 0)
             => (toF'[Len(toF')].g >= mAdmG /\ toF'[Len(toF')].s > mAdmS) )
        /\ ( (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
              /\ fConnEpoch' = fConnEpoch /\ fSeq' # fSeq /\ fHas)
             => (fGen' >= fGen /\ fSeq' > fSeq) )
    ]_vars

OnlyMatchingAppliedAdvances ==
    [][ (rBase' > rBase)
        => (mToR # <<>> /\ mToR' = Tail(mToR) /\ mConnEpoch' = mConnEpoch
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
             \/ (mToR # <<>> /\ mToR' = Tail(mToR) /\ Head(mToR).kind = "applied"
                 /\ rCredit = "awaiting" /\ rLease.kf /\ Head(mToR).g = rGen
                 /\ Head(mToR).s = rLease.s /\ rCredit' = "idle" /\ rBase' = rLease.s) )
    ]_vars

SlowReaderKeepsConnection ==
    [][ (mReady /\ ~pipeOpen /\ faults' = faults)
        => (mConnEpoch' = mConnEpoch /\ mReady' = mReady)
    ]_vars

KeyframeAppliesFromEmpty ==
    [][ (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
         /\ cSlot.connEpoch = fConnEpoch /\ cSlot.kf
         /\ ~(CheckMonotonicSeq /\ fHas /\ (cSlot.g < fGen \/ cSlot.s <= fSeq))
         /\ faults' = faults)
        => (fHas' /\ fGen' = cSlot.g /\ fSeq' = cSlot.s /\ fIid' = cSlot.iid)
    ]_vars

PublishIsWholeOrNothing ==
    [][ (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
         /\ cPendingAck'.kind \in {"rejected", "ref_miss"})
        => UNCHANGED frontendStateVars
    ]_vars

DeltaRefMissIsTargeted ==
    [][ (slotOwner = "slot" /\ slotOwner' = "main" /\ cSlot.kind = "frame"
         /\ cPendingAck'.kind = "rejected"
         /\ cPendingAck'.reason = "missing_window_reference")
        => cSlot.kf
    ]_vars

TerminalFailureStopsUnchangedRetry ==
    [][ /\ ( (mToR # <<>> /\ mToR' = Tail(mToR) /\ faults' = faults
              /\ mConnEpoch' = mConnEpoch
              /\ Head(mToR).kind = "rejected"
              /\ Head(mToR).disp = "terminal"
              /\ RendererMatchesBase(Head(mToR))
              /\ ~(rAdapt # NoAdapt /\ rAdapt.g = Head(mToR).g /\ rAdapt.s = Head(mToR).s /\ Head(mToR).reason = "resource_policy"))
             => (rCredit' = "idle" /\ rTerminal' = rLease.iid) )
        /\ ( (rTerminal > 0 /\ latestIid = rTerminal /\ ~rForceAdapted)
             => ~(rCredit = "idle" /\ rCredit' = "awaiting" /\ rLease'.iid = rTerminal /\ ~rLease'.adapted) )
    ]_vars

NoRecoveryLoop ==
    [](rNeedKf => <> (~rNeedKf \/ (rTerminal > 0 /\ rTerminal = latestIid /\ rCredit = "idle")))

SettledAt(i) ==
    \/ (i = 0 /\ mReady /\ fConnEpoch = mConnEpoch /\ ~fResync /\ rCredit = "idle" /\ fIid = 0)
    \/ (i > 0 /\ mReady /\ fConnEpoch = mConnEpoch
        /\ fHas /\ fIid = i /\ rBase = fSeq /\ rBaseIid = i
        /\ ~rNeedKf /\ ~fResync /\ rCredit = "idle" /\ fWindows = IntentWindows(i))
    \/ (i > 0 /\ mReady /\ fConnEpoch = mConnEpoch
        /\ rTerminal = i /\ rCredit = "idle"
        /\ (IF fHas THEN rBase <= fSeq ELSE rBase = 0))

Progress == <>[] SettledAt(latestIid)

====
