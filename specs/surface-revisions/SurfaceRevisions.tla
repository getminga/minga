-------------------------- MODULE SurfaceRevisions --------------------------
EXTENDS Naturals

(* Bounded TLA+ model for ADR-0013 decisions 2 to 6: revisioned surface rendering, evented Category 1 ETS stores with {epoch, rev}, two-cache separation across Renderer.Server and AckLease-gated per-frontend Adapter.GUI.Caches, offer-to-row-ID binding, direct-ETS surface projections, input_seq causality, and contiguous append streams.
 *
 * Low-level pipe backpressure, ResetProbe framing, and reader-thread handoff are already proved in specs/frame-protocol/FrameProtocol.tla and abstracted here to one in-flight frame per frontend.
 *
 * Action                 | Code modules (paths in sources.txt) or environment
 * -----------------------+------------------------------------------------------
 * StoreWrite             | MingaAgent.SessionStore / SessionCatalog, Minga.Session.ReviewIndex, Minga.Diagnostics, Minga.Extension.Badge: commit write, update single atomic ETS row {dir, {epoch, rev}, data}, broadcast Minga.Events wakeup (split-key defect models two keys).
 * StoreWriteBegin        | Split-key defect phase 1: writes version key before data key.
 * StoreWriteFinish       | Split-key defect phase 2: writes data key after version key.
 * StoreRestart           | Supervisor or headless VM restart of a Category 1 store: allocates a fresh epoch and resets rev to 1.
 * EditorBindCatalog      | MingaEditor + SessionsSidebarWorkflow + State.SessionsSidebar: observes :session_catalog_changed, reads atomic ETS snapshot, pins offer and row bindings to that {epoch, rev}.
 * EditorToggleOpen       | MingaEditor + State.SessionsSidebar: closes or reopens a Category 2 surface while keeping edOfferSeq monotonic across close/reopen, advancing edInputSeq.
 * EditorToggleSel        | MingaEditor user input: moves selection (for example expanding a :needs_you row while keeping edOffer stable), advancing edInputSeq.
 * StreamAppend           | Output / InstallOutput append stream (FLAG_CONTIGUOUS_IDS) appending rows.
 * StreamPrune            | Output / InstallOutput append stream pruning the oldest retained row.
 * EmitFrame(f)           | FrameIntent.from_editor_state + Renderer.State / UI.Builder (shared renCache) + Adapter.GUI / StructuredListEncoder (per-frontend AckLease speculative caches).
 * FrameApplied(f)        | rust/minga-frontend-core/src/chrome.rs Chrome::stage + chrome/drawers.rs + CommandDispatcher.swift + rust/minga-gtk/src/surface/drawers/mod.rs commit atomically and reply frame_applied; BEAM AckLease promotes ackBase[f].
 * FrameWindowRefMiss(f)  | Frontend rejects delta atomically on window_ref_miss without modifying Chrome and without requesting a global keyframe; BEAM rolls back inFlight[f] only.
 * FrameRejectedRetry(f)  | Retryable rejection: Chrome unchanged, BEAM resets ackBase[f] and requests a replacement keyframe.
 * FrameRejectedTerm(f)   | Terminal resource_policy rejection: Chrome unchanged, RejectionState records the failed material intent until store_versions or editor state changes.
 * FrontendReconnect(f)   | replace_connection / reset_probe on frontend f only: wipes f's client Chrome and BEAM cache independently of sibling frontends.
 *)

CONSTANTS
    Frontends,
    MaxWrites,
    MaxRestarts,
    MaxInputs,
    MaxFaults,
    MaxStreamAppends,
    Defect

VARIABLES
    \* Category 1 external ETS store
    storeEpoch,
    storeRev,
    storeData,
    etsVer,
    etsData,
    etsPending,
    nextData,
    writes,
    restarts,

    \* Editor state (offer-gated snapshot surface + append stream)
    edOpen,
    edPinnedVer,
    edOfferSeq,
    edOffer,
    edOfferData,
    edSel,
    edInputSeq,
    inputs,
    streamFirst,
    streamLast,
    streamAppends,
    streamPruned,

    \* Shared Renderer built-model cache owned exclusively by Renderer.Server (outside per-frontend Adapter.GUI.Caches)
    renCache,

    \* Per-frontend BEAM caches and frontend committed Chrome
    ackBase,
    inFlight,
    needKeyframe,
    termBlocked,
    cli,
    faults

vars == <<
    storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
    nextData, writes, restarts,
    edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
    streamFirst, streamLast, streamAppends, streamPruned,
    renCache,
    ackBase, inFlight, needKeyframe, termBlocked, cli, faults
>>

MaxData == MaxWrites + MaxRestarts
MaxOffer == 1 + MaxWrites + MaxRestarts + MaxInputs
Epochs == 1..(1 + MaxRestarts)
Revs == 1..(1 + MaxWrites)
Vers == Epochs \X Revs
DataVals == 0..MaxData
SelVals == {0, 1}
StreamFirstVals == 1..(1 + MaxStreamAppends)
StreamLastVals == 0..MaxStreamAppends

NoRenCache == [present |-> FALSE]
EmptyAckBase == [present |-> FALSE]
NoFrame == [present |-> FALSE]
NoBlock == [present |-> FALSE]

SameStream(f1, l1, f2, l2) ==
    \/ (l1 < f1 /\ l2 < f2)
    \/ (f1 = f2 /\ l1 = l2)

\* Material intent compared by RejectionState.blocks?/2 via Intent.same_material?/2. Includes shell_state fields (edOpen, edOffer, edPinnedVer, edSel) plus store_versions (etsVer). Under Defect = "intent-omits-store-version", etsVer is omitted so a direct-ETS surface (such as FileTree badges reading Diagnostics/Badge) stays permanently blocked after a store update.
CurrentMaterialIntent ==
    IF Defect = "intent-omits-store-version"
    THEN <<edOpen, edOffer, edPinnedVer, edSel, edInputSeq, streamFirst, streamLast>>
    ELSE <<edOpen, edOffer, edPinnedVer, edSel, edInputSeq, streamFirst, streamLast, etsVer>>

\* Authoritative full state tuple compared against a terminally rejected frame's rendered snapshot in Progress.
CurrentAuthoritativeState ==
    <<edOpen, edOffer, edPinnedVer, IF edOpen THEN storeData ELSE 0, IF edOpen THEN edSel ELSE 0, edInputSeq, streamFirst, streamLast, storeData>>

DefaultClient ==
    [ open        |-> FALSE,
      offer       |-> 0,
      data        |-> 0,
      sel         |-> 0,
      rowSel      |-> 0,
      directData  |-> 0,
      inputSeq    |-> 0,
      streamFirst |-> 1,
      streamLast  |-> 0,
      streamValid |-> TRUE ]

Init ==
    /\ storeEpoch = 1
    /\ storeRev = 1
    /\ storeData = 0
    /\ etsVer = <<1, 1>>
    /\ etsData = 0
    /\ etsPending = FALSE
    /\ nextData = 0
    /\ writes = 0
    /\ restarts = 0
    /\ edOpen = TRUE
    /\ edPinnedVer = <<1, 1>>
    /\ edOfferSeq = 1
    /\ edOffer = 1
    /\ edOfferData = 0
    /\ edSel = 0
    /\ edInputSeq = 0
    /\ inputs = 0
    /\ streamFirst = 1
    /\ streamLast = 0
    /\ streamAppends = 0
    /\ streamPruned = FALSE
    /\ renCache = NoRenCache
    /\ ackBase = [f \in Frontends |-> EmptyAckBase]
    /\ inFlight = [f \in Frontends |-> NoFrame]
    /\ needKeyframe = [f \in Frontends |-> TRUE]
    /\ termBlocked = [f \in Frontends |-> NoBlock]
    /\ cli = [f \in Frontends |-> DefaultClient]
    /\ faults = 0

\* ---------------------------------------------------------------------------
\* Category 1 external store actions
\* ---------------------------------------------------------------------------

\* Atomic write: updates storeData, storeRev, etsVer, and etsData in one ETS row.
StoreWrite ==
    /\ Defect # "split-ets-keys-torn-read"
    /\ ~etsPending
    /\ writes < MaxWrites
    /\ LET d == nextData + 1
           r == storeRev + 1
       IN /\ storeRev' = r
          /\ storeData' = d
          /\ etsVer' = <<storeEpoch, r>>
          /\ etsData' = d
          /\ nextData' = d
          /\ writes' = writes + 1
    /\ UNCHANGED <<
        storeEpoch, etsPending, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, ackBase, inFlight, needKeyframe, termBlocked, cli, faults
       >>

\* Split-key defect: writes version key before data key.
StoreWriteBegin ==
    /\ Defect = "split-ets-keys-torn-read"
    /\ ~etsPending
    /\ writes < MaxWrites
    /\ LET d == nextData + 1
           r == storeRev + 1
       IN /\ storeRev' = r
          /\ storeData' = d
          /\ etsVer' = <<storeEpoch, r>>
          /\ etsPending' = TRUE
          /\ nextData' = d
          /\ writes' = writes + 1
    /\ UNCHANGED <<
        storeEpoch, etsData, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, ackBase, inFlight, needKeyframe, termBlocked, cli, faults
       >>

StoreWriteFinish ==
    /\ Defect = "split-ets-keys-torn-read"
    /\ etsPending
    /\ etsData' = storeData
    /\ etsPending' = FALSE
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, ackBase, inFlight, needKeyframe, termBlocked, cli, faults
       >>

\* Store supervisor or VM restart: allocates a fresh epoch (unless defective) and resets rev to 1 with newly reconciled data.
StoreRestart ==
    /\ ~etsPending
    /\ restarts < MaxRestarts
    /\ LET e == IF Defect = "no-epoch-on-restart" THEN storeEpoch ELSE storeEpoch + 1
           d == nextData + 1
       IN /\ storeEpoch' = e
          /\ storeRev' = 1
          /\ storeData' = d
          /\ etsVer' = <<e, 1>>
          /\ etsData' = d
          /\ nextData' = d
          /\ restarts' = restarts + 1
    /\ UNCHANGED <<
        etsPending, writes,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, ackBase, inFlight, needKeyframe, termBlocked, cli, faults
       >>

\* ---------------------------------------------------------------------------
\* Editor actions (offer binding, user inputs, append-stream mutations)
\* ---------------------------------------------------------------------------

\* Editor receives :session_catalog_changed (or reconciles on open) and binds edOffer and edOfferData to the ETS snapshot's {epoch, rev}.
EditorBindCatalog ==
    /\ edOpen
    /\ edPinnedVer # etsVer
    /\ edOfferSeq < MaxOffer
    /\ edPinnedVer' = etsVer
    /\ edOfferData' = etsData
    /\ edOfferSeq' = edOfferSeq + 1
    /\ edOffer' = edOfferSeq + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, ackBase, inFlight, needKeyframe, termBlocked, cli, faults
       >>

\* User toggles selection (for example moving onto a :needs_you row, changing row expansion content while keeping edOffer stable) and advances edInputSeq.
EditorToggleSel ==
    /\ edOpen
    /\ inputs < MaxInputs
    /\ edSel' = IF edSel = 0 THEN 1 ELSE 0
    /\ edInputSeq' = edInputSeq + 1
    /\ inputs' = inputs + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, ackBase, inFlight, needKeyframe, termBlocked, cli, faults
       >>

\* User closes or reopens the Category 2 surface. Closing sets wire edOffer to 0 without resetting the monotonic edOfferSeq counter (unless Defect = "reused-offer-after-close"); Renderer.Server owns renCache eviction on EmitFrame so Editor never mutates Renderer state directly.
EditorToggleOpen ==
    /\ inputs < MaxInputs
    /\ edOfferSeq < MaxOffer
    /\ IF edOpen
       THEN /\ edOpen' = FALSE
            /\ edOffer' = 0
            /\ edOfferSeq' =
                   IF Defect = "reused-offer-after-close" THEN 0 ELSE edOfferSeq
            /\ UNCHANGED <<edPinnedVer, edOfferData>>
       ELSE /\ edOpen' = TRUE
            /\ edPinnedVer' = etsVer
            /\ edOfferData' = etsData
            /\ edOfferSeq' = edOfferSeq + 1
            /\ edOffer' = edOfferSeq + 1
    /\ edInputSeq' = edInputSeq + 1
    /\ inputs' = inputs + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edSel,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, ackBase, inFlight, needKeyframe, termBlocked, cli, faults
       >>

\* Append a new row ID to the contiguous Output / InstallOutput stream.
StreamAppend ==
    /\ streamAppends < MaxStreamAppends
    /\ streamLast' = streamLast + 1
    /\ streamAppends' = streamAppends + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamPruned,
        renCache, ackBase, inFlight, needKeyframe, termBlocked, cli, faults
       >>

\* Prune the oldest retained row from the bounded append stream.
StreamPrune ==
    /\ ~streamPruned
    /\ streamLast >= streamFirst
    /\ streamFirst < 1 + MaxStreamAppends
    /\ streamFirst' = streamFirst + 1
    /\ streamPruned' = TRUE
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamLast, streamAppends,
        renCache, ackBase, inFlight, needKeyframe, termBlocked, cli, faults
       >>

\* ---------------------------------------------------------------------------
\* Renderer & per-frontend Adapter.GUI.Caches emission
\* ---------------------------------------------------------------------------

NeedsEmit(f) ==
    \/ needKeyframe[f]
    \/ ~ackBase[f].present
    \/ (ackBase[f].present /\
         ( \/ ackBase[f].open # edOpen
           \/ (edOpen /\ (ackBase[f].ver # edPinnedVer
                          \/ ackBase[f].offer # edOffer
                          \/ ackBase[f].sel # edSel
                          \/ (Defect = "renderer-reads-newer-ets-under-old-offer"
                              /\ ackBase[f].data # etsData)))
           \/ ackBase[f].directVer # etsVer
           \/ ackBase[f].inputSeq # edInputSeq
           \/ ~SameStream(ackBase[f].streamFirst, ackBase[f].streamLast, streamFirst, streamLast) ))

EmitBlocked(f) ==
    termBlocked[f].present /\ termBlocked[f].intent = CurrentMaterialIntent

EmitFrame(f) ==
    /\ ~inFlight[f].present
    /\ NeedsEmit(f)
    /\ ~EmitBlocked(f)
    /\ LET isKeyframe == needKeyframe[f]
           \* On keyframe, Adapter.GUI.Caches resets baseline to EmptyAckBase unless defective.
           effBase ==
               IF isKeyframe /\ Defect # "skip-adapter-reset-on-keyframe"
               THEN EmptyAckBase
               ELSE ackBase[f]
           \* Renderer uses edOfferData pinned to edOffer, unless defective.
           sourceData ==
               IF Defect = "renderer-reads-newer-ets-under-old-offer"
               THEN etsData
               ELSE edOfferData
           \* Shared Renderer.Server built-model cache: evict when closed, hit when depKey matches, otherwise build. Downstream frame payload reads directly from nextRenCache so renCache hits genuinely flow onto the wire.
           nextRenCache ==
               IF ~edOpen
               THEN NoRenCache
               ELSE IF renCache.present
                       /\ renCache.ver = edPinnedVer
                       /\ renCache.offer = edOffer
                       /\ renCache.sel = edSel
                       /\ Defect # "renderer-reads-newer-ets-under-old-offer"
                    THEN renCache
                    ELSE [ present |-> TRUE,
                           ver     |-> edPinnedVer,
                           data    |-> sourceData,
                           offer   |-> edOffer,
                           sel     |-> edSel ]
           builtData == IF nextRenCache.present THEN nextRenCache.data ELSE 0
           builtSel == IF nextRenCache.present THEN nextRenCache.sel ELSE 0
           directData == etsData
           \* Determine wire command for the offer-gated Category 2 surface.
           surfaceCmd ==
               IF ~edOpen
               THEN IF effBase.present /\ effBase.open
                    THEN IF Defect = "omit-delta-close" THEN "omit" ELSE "hide"
                    ELSE "omit"
               ELSE IF ~effBase.present \/ ~effBase.open
                    THEN "replace"
                    ELSE IF effBase.ver = edPinnedVer
                            /\ effBase.offer = edOffer
                            /\ (effBase.sel = builtSel \/ Defect = "stale-input-seq-echo")
                            /\ (Defect # "renderer-reads-newer-ets-under-old-offer"
                                \/ effBase.data = builtData)
                         THEN "omit"
                         ELSE IF effBase.offer = edOffer
                                 /\ effBase.ver = edPinnedVer
                                 /\ effBase.sel # builtSel
                                 /\ Defect = "same-offer-drops-updated-rows"
                              THEN "meta_only"
                              ELSE "replace"
           \* Determine wire command for the direct-ETS Category 2 projection (such as FileTree diagnostic badges).
           directCmd ==
               IF ~effBase.present \/ effBase.directVer # etsVer
               THEN "replace"
               ELSE "omit"
           \* Determine wire command for the FLAG_CONTIGUOUS_IDS append stream.
           streamCmd ==
               IF ~effBase.present
               THEN IF streamLast >= streamFirst
                    THEN IF Defect = "stream-append-on-keyframe" THEN "append" ELSE "replace"
                    ELSE "omit"
               ELSE IF SameStream(effBase.streamFirst, effBase.streamLast, streamFirst, streamLast)
                    THEN "omit"
                    ELSE IF effBase.streamFirst = streamFirst
                            /\ streamLast > effBase.streamLast
                            /\ effBase.streamLast >= effBase.streamFirst
                         THEN "append"
                         ELSE "replace"
           appendFrom ==
               IF ~effBase.present THEN 1 ELSE effBase.streamLast + 1
           nextBase ==
               [ present     |-> TRUE,
                 open        |-> edOpen,
                 ver         |-> edPinnedVer,
                 data        |-> builtData,
                 offer       |-> edOffer,
                 sel         |-> builtSel,
                 directVer   |-> etsVer,
                 directData  |-> directData,
                 inputSeq    |-> edInputSeq,
                 streamFirst |-> streamFirst,
                 streamLast  |-> streamLast ]
           renderedState ==
               <<edOpen, edOffer, edPinnedVer, builtData, builtSel, edInputSeq, streamFirst, streamLast, directData>>
           frame ==
               [ present       |-> TRUE,
                 kind          |-> IF isKeyframe THEN "keyframe" ELSE "delta",
                 matIntent     |-> CurrentMaterialIntent,
                 renderedState |-> renderedState,
                 open          |-> edOpen,
                 offer         |-> edOffer,
                 surfaceCmd    |-> surfaceCmd,
                 payloadData   |-> builtData,
                 payloadSel    |-> builtSel,
                 directCmd     |-> directCmd,
                 directData    |-> directData,
                 inputSeq      |-> edInputSeq,
                 streamCmd     |-> streamCmd,
                 appendFrom    |-> appendFrom,
                 streamFirst   |-> streamFirst,
                 streamLast    |-> streamLast,
                 nextBase      |-> nextBase ]
       IN /\ renCache' = nextRenCache
          /\ inFlight' = [inFlight EXCEPT ![f] = frame]
          /\ IF Defect = "commit-adapter-cache-before-ack"
             THEN ackBase' = [ackBase EXCEPT ![f] = nextBase]
             ELSE UNCHANGED ackBase
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        needKeyframe, termBlocked, cli, faults
       >>

\* ---------------------------------------------------------------------------
\* Frontend settlement & fault actions
\* ---------------------------------------------------------------------------

\* Frontend commits frame atomically (wiping Chrome on keyframe first) and sends frame_applied; BEAM AckLease promotes ackBase[f] and clears recovery/blocks.
FrameApplied(f) ==
    /\ inFlight[f].present
    /\ LET fr == inFlight[f]
           \* Keyframe starts from DefaultClient (Chrome::default()); delta clones cli[f].
           baseCli == IF fr.kind = "keyframe" THEN DefaultClient ELSE cli[f]
           \* Apply offer-gated Category 2 surface command.
           afterSurface ==
               CASE fr.surfaceCmd = "omit" ->
                        baseCli
                 [] fr.surfaceCmd = "hide" ->
                        [baseCli EXCEPT !.open = FALSE, !.offer = 0, !.data = 0, !.sel = 0, !.rowSel = 0]
                 [] fr.surfaceCmd = "meta_only" ->
                        \* replace_rows = 0 updates metadata sel, keeps prior rowSel on delta (and silently blanks rows on keyframe without base).
                        IF fr.kind = "keyframe"
                        THEN [baseCli EXCEPT !.open = TRUE, !.offer = fr.offer, !.data = 0, !.sel = fr.payloadSel, !.rowSel = 0]
                        ELSE [baseCli EXCEPT !.open = TRUE, !.offer = fr.offer, !.sel = fr.payloadSel]
                 [] fr.surfaceCmd = "replace" ->
                        [baseCli EXCEPT !.open = TRUE, !.offer = fr.offer, !.data = fr.payloadData, !.sel = fr.payloadSel, !.rowSel = fr.payloadSel]
           afterDirect ==
               IF fr.directCmd = "replace"
               THEN [afterSurface EXCEPT !.directData = fr.directData]
               ELSE afterSurface
           \* Apply contiguous append-stream command (FLAG_CONTIGUOUS_IDS).
           afterStream ==
               CASE fr.streamCmd = "omit" ->
                        afterDirect
                 [] fr.streamCmd = "replace" ->
                        [afterDirect EXCEPT !.streamFirst = fr.streamFirst, !.streamLast = fr.streamLast]
                 [] fr.streamCmd = "append" ->
                        IF fr.kind = "keyframe" \/ fr.appendFrom # afterDirect.streamLast + 1
                        THEN [afterDirect EXCEPT !.streamValid = FALSE]
                        ELSE [afterDirect EXCEPT !.streamLast = fr.streamLast]
           finalCli == [afterStream EXCEPT !.inputSeq = fr.inputSeq]
       IN /\ cli' = [cli EXCEPT ![f] = finalCli]
          /\ ackBase' = [ackBase EXCEPT ![f] = fr.nextBase]
          /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
          /\ needKeyframe' = [needKeyframe EXCEPT ![f] = FALSE]
          /\ termBlocked' = [termBlocked EXCEPT ![f] = NoBlock]
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, faults
       >>

\* Delta window_ref_miss: frontend discards the entire frame (cli[f] unchanged) and BEAM recovers with a targeted delta (no global keyframe).
FrameWindowRefMiss(f) ==
    /\ inFlight[f].present
    /\ inFlight[f].kind = "delta"
    /\ faults < MaxFaults
    /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
    /\ faults' = faults + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, ackBase, needKeyframe, termBlocked, cli
       >>

\* Retryable frame_rejected: frontend discards frame (cli[f] unchanged), BEAM sets needKeyframe[f] = TRUE and resets ackBase[f] (unless defective).
FrameRejectedRetry(f) ==
    /\ inFlight[f].present
    /\ faults < MaxFaults
    /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
    /\ needKeyframe' = [needKeyframe EXCEPT ![f] = TRUE]
    /\ ackBase' =
           IF Defect = "skip-adapter-reset-on-keyframe"
           THEN ackBase
           ELSE [ackBase EXCEPT ![f] = EmptyAckBase]
    /\ faults' = faults + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, termBlocked, cli
       >>

\* Terminal resource_policy rejection: frontend discards frame (cli[f] unchanged), does not request a keyframe, and RejectionState blocks identical material intents.
FrameRejectedTerm(f) ==
    /\ inFlight[f].present
    /\ faults < MaxFaults
    /\ LET fr == inFlight[f]
       IN /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
          /\ termBlocked' =
                 [termBlocked EXCEPT ![f] =
                     [present |-> TRUE, intent |-> fr.matIntent, renderedState |-> fr.renderedState]]
          /\ faults' = faults + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache, ackBase, needKeyframe, cli
       >>

\* Frontend reconnect / replace_connection / reset_probe scoped to frontend f only.
FrontendReconnect(f) ==
    /\ faults < MaxFaults
    /\ cli' = [cli EXCEPT ![f] = DefaultClient]
    /\ ackBase' =
           IF Defect = "skip-adapter-reset-on-keyframe"
           THEN ackBase
           ELSE [ackBase EXCEPT ![f] = EmptyAckBase]
    /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
    /\ needKeyframe' = [needKeyframe EXCEPT ![f] = TRUE]
    /\ termBlocked' = [termBlocked EXCEPT ![f] = NoBlock]
    /\ faults' = faults + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, etsVer, etsData, etsPending,
        nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edSel, edInputSeq, inputs,
        streamFirst, streamLast, streamAppends, streamPruned,
        renCache
       >>

Next ==
    \/ StoreWrite
    \/ StoreWriteBegin
    \/ StoreWriteFinish
    \/ StoreRestart
    \/ EditorBindCatalog
    \/ EditorToggleSel
    \/ EditorToggleOpen
    \/ StreamAppend
    \/ StreamPrune
    \/ \E f \in Frontends :
           \/ EmitFrame(f)
           \/ FrameApplied(f)
           \/ FrameWindowRefMiss(f)
           \/ FrameRejectedRetry(f)
           \/ FrameRejectedTerm(f)
           \/ FrontendReconnect(f)

\* Healthy pipeline fairness: once bounded writes, inputs, restarts, and faults stop, catalog binding, frame emission, and healthy settlement make progress.
Fairness ==
    /\ WF_vars(StoreWriteFinish)
    /\ WF_vars(EditorBindCatalog)
    /\ \A f \in Frontends :
           /\ WF_vars(EmitFrame(f))
           /\ WF_vars(FrameApplied(f))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---------------------------------------------------------------------------
\* Safety invariants
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ storeEpoch \in Epochs
    /\ storeRev \in Revs
    /\ storeData \in DataVals
    /\ etsVer \in Vers
    /\ etsData \in DataVals
    /\ etsPending \in BOOLEAN
    /\ nextData \in DataVals
    /\ writes \in 0..MaxWrites
    /\ restarts \in 0..MaxRestarts
    /\ edOpen \in BOOLEAN
    /\ edPinnedVer \in Vers
    /\ edOfferSeq \in 0..MaxOffer
    /\ edOffer \in 0..MaxOffer
    /\ edOfferData \in DataVals
    /\ edSel \in SelVals
    /\ edInputSeq \in 0..MaxInputs
    /\ inputs \in 0..MaxInputs
    /\ streamFirst \in StreamFirstVals
    /\ streamLast \in StreamLastVals
    /\ streamAppends \in 0..MaxStreamAppends
    /\ streamPruned \in BOOLEAN
    /\ renCache.present \in BOOLEAN
    /\ faults \in 0..MaxFaults
    /\ \A f \in Frontends :
           /\ ackBase[f].present \in BOOLEAN
           /\ inFlight[f].present \in BOOLEAN
           /\ termBlocked[f].present \in BOOLEAN
           /\ needKeyframe[f] \in BOOLEAN
           /\ cli[f].open \in BOOLEAN
           /\ cli[f].offer \in 0..MaxOffer
           /\ cli[f].data \in DataVals
           /\ cli[f].sel \in SelVals
           /\ cli[f].rowSel \in SelVals
           /\ cli[f].directData \in DataVals
           /\ cli[f].inputSeq \in 0..MaxInputs
           /\ cli[f].streamFirst \in StreamFirstVals
           /\ cli[f].streamLast \in StreamLastVals
           /\ cli[f].streamValid \in BOOLEAN

\* Atomic ETS reads never pair a version with mismatched payload data once the store settles. Falsified by bugs/split-ets-keys-torn-read.cfg.
NoTornSnapshot ==
    /\ (~etsPending /\ edPinnedVer = <<storeEpoch, storeRev>>) => edOfferData = storeData
    /\ (~etsPending /\ renCache.present /\ renCache.ver = <<storeEpoch, storeRev>>) =>
           renCache.data = storeData

\* A restarted store's {epoch, 1} never collides with a cached {epoch, 1} holding older data. Falsified by bugs/no-epoch-on-restart.cfg.
NoStaleCacheAfterRestart ==
    /\ (~etsPending /\ renCache.present /\ renCache.ver = etsVer) =>
           renCache.data = etsData
    /\ \A f \in Frontends :
           /\ (~etsPending /\ ackBase[f].present /\ ackBase[f].open /\ ackBase[f].ver = etsVer) =>
                  ackBase[f].data = etsData
           /\ (~etsPending /\ ackBase[f].present /\ ackBase[f].directVer = etsVer) =>
                  ackBase[f].directData = etsData

\* Whenever no frame is in flight and ackBase[f] is populated, the frontend's committed Chrome matches BEAM's ackBase[f] exactly. Falsified by commit-adapter-cache-before-ack, skip-adapter-reset-on-keyframe, and omit-delta-close.
FrontendMatchesAckBase ==
    \A f \in Frontends :
        (~inFlight[f].present /\ ackBase[f].present) =>
            /\ cli[f].open = ackBase[f].open
            /\ (ackBase[f].open =>
                  /\ cli[f].offer = ackBase[f].offer
                  /\ cli[f].data = ackBase[f].data
                  /\ cli[f].sel = ackBase[f].sel)
            /\ cli[f].directData = ackBase[f].directData
            /\ SameStream(cli[f].streamFirst, cli[f].streamLast, ackBase[f].streamFirst, ackBase[f].streamLast)

\* A frontend surface_action(cli[f].offer) accepted by the Editor (cli[f].offer = edOffer) always targets the exact logical data the user saw on screen. Falsified by bugs/renderer-reads-newer-ets-under-old-offer.cfg and bugs/reused-offer-after-close.cfg.
ActionMatchesDisplayedRow ==
    \A f \in Frontends :
        (cli[f].open /\ edOpen /\ cli[f].offer = edOffer) =>
            cli[f].data = edOfferData

\* Expanding or mutating row content while keeping the same offer must deliver replacement rows, never leaving rowSel stale behind header sel. Falsified by bugs/same-offer-drops-updated-rows.cfg.
NoSilentRowDropOnSameOffer ==
    \A f \in Frontends :
        cli[f].open => cli[f].rowSel = cli[f].sel

\* Echoing edInputSeq in commit_frame requires every surface mutation from inputs <= edInputSeq to be reflected in cli[f]. Falsified by bugs/stale-input-seq-echo.cfg.
InputSeqCausality ==
    \A f \in Frontends :
        (cli[f].inputSeq = edInputSeq /\ edInputSeq > 0) =>
            /\ cli[f].open = edOpen
            /\ (edOpen => cli[f].sel = edSel)

\* Append streams never violate FLAG_CONTIGUOUS_IDS continuity or send replace_rows = 2 on a keyframe. Falsified by bugs/stream-append-on-keyframe.cfg.
StreamExactDelivery ==
    \A f \in Frontends : cli[f].streamValid

\* Reconnecting one frontend never mutates any sibling frontend's cache or Chrome.
ConnectionScopedReset ==
    [][\A f \in Frontends :
         FrontendReconnect(f) =>
             \A g \in Frontends \ {f} :
                 /\ cli'[g] = cli[g]
                 /\ ackBase'[g] = ackBase[g]
                 /\ inFlight'[g] = inFlight[g]
                 /\ needKeyframe'[g] = needKeyframe[g]
                 /\ termBlocked'[g] = termBlocked[g]]_vars

\* ---------------------------------------------------------------------------
\* Liveness property
\* ---------------------------------------------------------------------------

Converged(f) ==
    /\ ~inFlight[f].present
    /\ ~needKeyframe[f]
    /\ cli[f].open = edOpen
    /\ (edOpen =>
          /\ cli[f].offer = edOffer
          /\ cli[f].data = storeData
          /\ cli[f].sel = edSel
          /\ cli[f].rowSel = edSel)
    /\ cli[f].directData = storeData
    /\ cli[f].inputSeq = edInputSeq
    /\ SameStream(cli[f].streamFirst, cli[f].streamLast, streamFirst, streamLast)

\* Once bounded writes, inputs, restarts, and faults stop, every frontend either converges to exact authoritative state or stays legitimately halted on a terminal rejection whose rendered state matches the current authoritative state. Falsified by bugs/intent-omits-store-version.cfg.
Progress ==
    <>(\A f \in Frontends :
          \/ Converged(f)
          \/ (termBlocked[f].present /\ termBlocked[f].renderedState = CurrentAuthoritativeState))

=============================================================================
