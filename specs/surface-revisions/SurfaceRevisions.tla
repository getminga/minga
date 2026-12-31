-------------------------- MODULE SurfaceRevisions --------------------------
EXTENDS Naturals

(* Bounded TLA+ model for ADR-0013 decisions 2 to 6: revisioned surface rendering, evented Category 1 ETS stores with {epoch, rev}, asynchronous Editor -> Renderer intent submission, two-cache separation across Renderer.Server and AckLease-gated per-frontend Adapter.GUI.Caches, ascending wire row IDs with offer-pinned logical keys across reorders, in-place versus new-connection resets, input_seq history causality without reopening terminal rejections on input echo, and Install Output's strict contiguous append stream (FLAG_CONTIGUOUS_IDS) including open zero-row drawers on keyframes.
 *
 * Output's gap-tolerant append semantics (FLAG_CONTIGUOUS_IDS clear) are specified in ADR-0013 decision 5 and docs/GUI_PROTOCOL.md; this model checks Install Output's stricter contiguous-ID contract. Low-level pipe backpressure, ResetProbe framing, and reader-thread handoff are already proved in specs/frame-protocol/FrameProtocol.tla and abstracted here to one in-flight frame per frontend.
 *
 * Action                   | Code modules (paths in sources.txt) or environment
 * -------------------------+------------------------------------------------------
 * StoreWrite               | MingaAgent.SessionStore / SessionCatalog, Minga.Session.ReviewIndex, Minga.Diagnostics, Minga.Extension.Badge: commit write, update single atomic ETS row {key, {epoch, rev}, {data, order}}, broadcast Minga.Events wakeup.
 * StoreWriteBegin          | Split-key defect phase 1: writes version key before payload key.
 * StoreWriteFinish         | Split-key defect phase 2: writes payload key after version key.
 * StoreRestart             | Supervisor or headless VM restart of a Category 1 store: allocates a fresh epoch and resets rev to 1.
 * EditorBindCatalog        | MingaEditor + SessionsSidebarWorkflow + State.SessionsSidebar: consumes :session_catalog_changed, reads atomic ETS snapshot, pins offer and offered_rows (ascending wire IDs -> logical keys) to that {epoch, rev}.
 * EditorToggleSel          | MingaEditor user input: moves selection (for example expanding a :needs_you row while keeping edOffer stable), advancing edInputSeq and recording inputExpected.
 * EditorToggleOpen         | MingaEditor + State.SessionsSidebar: closes or reopens a Category 2 surface while keeping edOfferSeq monotonic across close/reopen, advancing edInputSeq and recording inputExpected.
 * EditorNoopInput          | MingaEditor user input that changes no material UI field (pure input_seq echo), advancing edInputSeq only.
 * EditorSubmitIntent       | MingaEditor.Renderer + FrameIntent.from_editor_state: captures compact version keys (pinnedVer, storeVer) and scalar state asynchronously into pendingIntent without copying ETS payloads.
 * StreamAppend             | InstallOutput append stream (FLAG_CONTIGUOUS_IDS) appending a new contiguous row ID.
 * StreamPrune              | InstallOutput append stream pruning the oldest retained row.
 * RendererDeferStaleIntent | Renderer.Server cache miss seeing etsVer # intent version: refuses to cache or stamp newer ETS data under an older intent version/offer and requests a fresh EditorSubmitIntent.
 * EmitFrame(f)             | Renderer.Server + UI.Builder (shared renCache/directCache) + Adapter.GUI / StructuredListEncoder (per-frontend AckLease speculative caches).
 * FrameApplied(f)          | rust/minga-frontend-core/src/chrome.rs Chrome::stage + chrome/drawers.rs + CommandDispatcher.swift + rust/minga-gtk/src/surface/drawers/mod.rs commit atomically and reply frame_applied; AckHandler / AckLease promotes ackBase[f].
 * FrameWindowRefMiss(f)    | Frontend rejects delta atomically on window_ref_miss without modifying Chrome; RecoveryHandler rolls back inFlight[f] only.
 * FrameRejectedRetry(f)    | Retryable rejection: Chrome unchanged, RecoveryHandler resets ackBase[f] and requests a replacement keyframe.
 * FrameRejectedTerm(f)     | Terminal resource_policy rejection: Chrome unchanged, RejectionState records the failed material intent (excluding input_seq) until store_versions or material editor state changes.
 * FrontendNewConnection(f) | Renderer.State.reset_after_ready(:new_connection) on frontend f only: wipes f's client Chrome, BEAM cache, and terminal rejection independently of sibling frontends.
 * FrontendInPlaceReset(f)  | Renderer.State.reset_after_ready(:in_place_reset / reset_probe) + rust/minga-model/src/model.rs Model::reset_connection on frontend f only: resets f's wire baseline and requests keyframe while preserving the displayed view cli[f] and RejectionState.
 * FrontendClick(f)         | User clicks wire row 1 on frontend f, queuing surface_action(offer, row_id = 1) tagged with the logical session key displayed at row 1.
 * EditorHandleClick(f)     | SessionsSidebarWorkflow validates action.offer = edOffer and resolves offered_rows[row_id]; checks exact match against the displayed logical session.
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
    storeOrder,
    etsVer,
    etsData,
    etsOrder,
    etsPending,
    verData,
    verOrder,
    nextData,
    writes,
    restarts,
    wakeupPending,

    \* Editor state (offer-gated snapshot surface + Install Output append stream + input history)
    edOpen,
    edPinnedVer,
    edOfferSeq,
    edOffer,
    edOfferData,
    edOfferedRows,
    edSel,
    edInputSeq,
    inputExpected,
    inputs,
    streamOpen,
    streamOffer,
    streamFirst,
    streamLast,
    streamAppends,
    streamPruned,

    \* Asynchronous Editor -> Renderer submission boundary
    editorDirty,
    pendingIntent,
    refreshRequested,

    \* Shared Renderer built-model caches owned exclusively by Renderer.Server (outside per-frontend Adapter.GUI.Caches)
    renCache,
    directCache,

    \* Per-frontend BEAM caches, committed Chrome, and queued user clicks
    connEpoch,
    ackBase,
    inFlight,
    needKeyframe,
    termBlocked,
    cli,
    queuedClick,
    clicks,
    clickMismatch,
    faults,
    publication

vars == <<
    storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
    verData, verOrder, nextData, writes, restarts, wakeupPending,
    edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
    streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
    editorDirty, pendingIntent, refreshRequested,
    renCache, directCache,
    connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
>>

MaxData == MaxWrites + MaxRestarts
MaxOffer == 1 + MaxWrites + MaxRestarts + MaxInputs
Epochs == 1..(1 + MaxRestarts)
Revs == 1..(1 + MaxWrites)
Vers == Epochs \X Revs
DataVals == 0..MaxData
Orders == {<<1, 2>>, <<2, 1>>}
SelVals == {0, 1}
StreamFirstVals == 1..(1 + MaxStreamAppends)
StreamLastVals == 0..MaxStreamAppends

FlipOrder(ord) == IF ord = <<1, 2>> THEN <<2, 1>> ELSE <<1, 2>>

NoIntent == [present |-> FALSE]
NoRenCache == [present |-> FALSE]
NoDirectCache == [present |-> FALSE]
EmptyAckBase == [present |-> FALSE]
NoFrame == [present |-> FALSE]
NoBlock == [present |-> FALSE]
NoClick == [present |-> FALSE]

SameStream(f1, l1, f2, l2) ==
    \/ (l1 < f1 /\ l2 < f2)
    \/ (f1 = f2 /\ l1 = l2)

CurrentIntent ==
    [ present     |-> TRUE,
      open        |-> edOpen,
      pinnedVer   |-> edPinnedVer,
      offer       |-> edOffer,
      sel         |-> edSel,
      inputSeq    |-> edInputSeq,
      storeVer    |-> etsVer,
      streamOpen  |-> streamOpen,
      streamOffer |-> streamOffer,
      streamFirst |-> streamFirst,
      streamLast  |-> streamLast ]

\* Material intent compared by FrameIntent.same_material?/2 and RejectionState.blocks?/2. Excludes inputSeq so pure input echoes never reopen a terminal rejection. Under Defect = "intent-omits-store-version", storeVer is omitted; under Defect = "input-echo-reopens-terminal-reject", inputSeq is erroneously included.
MaterialIntentNoSeq(intent) ==
    IF Defect \in {"intent-omits-store-version", "intent-omits-store-version-after-settled"}
    THEN <<intent.open, intent.offer, intent.pinnedVer, intent.sel,
           intent.streamOpen, intent.streamOffer, intent.streamFirst, intent.streamLast>>
    ELSE <<intent.open, intent.offer, intent.pinnedVer, intent.sel,
           intent.streamOpen, intent.streamOffer, intent.streamFirst, intent.streamLast, intent.storeVer>>

MaterialIntent(intent) ==
    IF Defect = "input-echo-reopens-terminal-reject"
    THEN <<intent.open, intent.offer, intent.pinnedVer, intent.sel, intent.inputSeq,
           intent.streamOpen, intent.streamOffer, intent.streamFirst, intent.streamLast, intent.storeVer>>
    ELSE MaterialIntentNoSeq(intent)

\* Authoritative material state (excluding edInputSeq) compared against a terminally rejected frame's rendered snapshot in Progress.
AuthoritativeMaterialState ==
    <<edOpen, edOffer, edPinnedVer,
      IF edOpen THEN storeData ELSE 0,
      IF edOpen THEN storeOrder ELSE <<1, 2>>,
      IF edOpen THEN edSel ELSE 0,
      streamOpen, streamOffer, streamFirst, streamLast, storeData>>

DefaultClient ==
    [ open         |-> FALSE,
      offer        |-> 0,
      data         |-> 0,
      wireOrder    |-> <<1, 2>>,
      wireIdsValid |-> TRUE,
      sel          |-> 0,
      rowSel       |-> 0,
      directData   |-> 0,
      inputSeq     |-> 0,
      streamOpen   |-> FALSE,
      streamOffer  |-> 0,
      streamFirst  |-> 1,
      streamLast   |-> 0,
      streamValid  |-> TRUE ]

Init ==
    /\ storeEpoch = 1
    /\ storeRev = 1
    /\ storeData = 0
    /\ storeOrder = <<1, 2>>
    /\ etsVer = <<1, 1>>
    /\ etsData = 0
    /\ etsOrder = <<1, 2>>
    /\ etsPending = FALSE
    /\ verData = [v \in Vers |-> 0]
    /\ verOrder = [v \in Vers |-> <<1, 2>>]
    /\ nextData = 0
    /\ writes = 0
    /\ restarts = 0
    /\ wakeupPending = FALSE
    /\ edOpen = TRUE
    /\ edPinnedVer = <<1, 1>>
    /\ edOfferSeq = 1
    /\ edOffer = 1
    /\ edOfferData = 0
    /\ edOfferedRows = <<1, 2>>
    /\ edSel = 0
    /\ edInputSeq = 0
    /\ inputExpected = [s \in 0..MaxInputs |-> [open |-> TRUE, sel |-> 0]]
    /\ inputs = 0
    /\ streamOpen = TRUE
    /\ streamOffer = 1
    /\ streamFirst = 1
    /\ streamLast = 0
    /\ streamAppends = 0
    /\ streamPruned = FALSE
    /\ editorDirty = TRUE
    /\ pendingIntent = NoIntent
    /\ refreshRequested = FALSE
    /\ renCache = NoRenCache
    /\ directCache = NoDirectCache
    /\ connEpoch = [f \in Frontends |-> 1]
    /\ ackBase = [f \in Frontends |-> EmptyAckBase]
    /\ inFlight = [f \in Frontends |-> NoFrame]
    /\ needKeyframe = [f \in Frontends |-> TRUE]
    /\ termBlocked = [f \in Frontends |-> NoBlock]
    /\ cli = [f \in Frontends |-> DefaultClient]
    /\ queuedClick = [f \in Frontends |-> NoClick]
    /\ clicks = 0
    /\ clickMismatch = FALSE
    /\ faults = 0

\* ---------------------------------------------------------------------------
\* Category 1 external store actions
\* ---------------------------------------------------------------------------

\* Atomic write: commits new data and swapped session order into one ETS row and queues a Minga.Events wakeup (unless Defect = "missing-store-wakeup").
StoreWrite ==
    /\ Defect # "split-ets-keys-torn-read"
    /\ (Defect # "intent-omits-store-version-after-settled"
        \/ (~edOpen /\ \E f \in Frontends : cli[f].open /\ termBlocked[f].present))
    /\ (Defect # "missing-store-wakeup"
        \/ (\A f \in Frontends : cli[f].open /\ ~inFlight[f].present /\ ~needKeyframe[f] /\ ~editorDirty))
    /\ ~etsPending
    /\ writes < MaxWrites
    /\ LET d == nextData + 1
           r == storeRev + 1
           ord == FlipOrder(storeOrder)
           v == <<storeEpoch, r>>
       IN /\ storeRev' = r
          /\ storeData' = d
          /\ storeOrder' = ord
          /\ etsVer' = v
          /\ etsData' = d
          /\ etsOrder' = ord
          /\ verData' = [verData EXCEPT ![v] = d]
          /\ verOrder' = [verOrder EXCEPT ![v] = ord]
          /\ nextData' = d
          /\ writes' = writes + 1
          /\ wakeupPending' = IF Defect = "missing-store-wakeup" THEN wakeupPending ELSE TRUE
    /\ UNCHANGED <<
        storeEpoch, etsPending, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* Split-key defect phase 1: writes version key before payload key.
StoreWriteBegin ==
    /\ Defect = "split-ets-keys-torn-read"
    /\ ~etsPending
    /\ writes < MaxWrites
    /\ LET d == nextData + 1
           r == storeRev + 1
           ord == FlipOrder(storeOrder)
           v == <<storeEpoch, r>>
       IN /\ storeRev' = r
          /\ storeData' = d
          /\ storeOrder' = ord
          /\ etsVer' = v
          /\ etsPending' = TRUE
          /\ verData' = [verData EXCEPT ![v] = d]
          /\ verOrder' = [verOrder EXCEPT ![v] = ord]
          /\ nextData' = d
          /\ writes' = writes + 1
          /\ wakeupPending' = TRUE
    /\ UNCHANGED <<
        storeEpoch, etsData, etsOrder, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

StoreWriteFinish ==
    /\ Defect = "split-ets-keys-torn-read"
    /\ etsPending
    /\ etsData' = storeData
    /\ etsOrder' = storeOrder
    /\ etsPending' = FALSE
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* Store supervisor or VM restart: allocates a fresh epoch (unless defective), resets rev to 1 with newly reconciled data/order, and broadcasts wakeup.
StoreRestart ==
    /\ ~etsPending
    /\ restarts < MaxRestarts
    /\ LET e == IF Defect = "no-epoch-on-restart" THEN storeEpoch ELSE storeEpoch + 1
           d == nextData + 1
           ord == FlipOrder(storeOrder)
           v == <<e, 1>>
       IN /\ storeEpoch' = e
          /\ storeRev' = 1
          /\ storeData' = d
          /\ storeOrder' = ord
          /\ etsVer' = v
          /\ etsData' = d
          /\ etsOrder' = ord
          /\ verData' = [verData EXCEPT ![v] = d]
          /\ verOrder' = [verOrder EXCEPT ![v] = ord]
          /\ nextData' = d
          /\ restarts' = restarts + 1
          /\ wakeupPending' = TRUE
    /\ UNCHANGED <<
        etsPending, writes,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* ---------------------------------------------------------------------------
\* Editor actions (wakeup delivery, user inputs, intent capture, click handling)
\* ---------------------------------------------------------------------------

\* Editor consumes :session_catalog_changed (or a Renderer stale-intent refresh when edPinnedVer # etsVer), reads atomic ETS snapshot, binds offered_rows (ascending wire IDs -> logical keys), marks editorDirty, and bumps edOffer when the bound version advances (unless Defect = "reorder-without-offer-bump").
EditorBindCatalog ==
    /\ edOpen
    /\ (wakeupPending \/ (refreshRequested /\ edPinnedVer # etsVer))
    /\ (edPinnedVer = etsVer \/ Defect = "reorder-without-offer-bump" \/ edOfferSeq < MaxOffer)
    /\ edPinnedVer' = etsVer
    /\ edOfferData' = etsData
    /\ edOfferedRows' = etsOrder
    /\ wakeupPending' = FALSE
    /\ refreshRequested' = FALSE
    /\ editorDirty' = TRUE
    /\ IF edPinnedVer # etsVer /\ Defect # "reorder-without-offer-bump"
       THEN /\ edOfferSeq' = edOfferSeq + 1
            /\ edOffer' = edOfferSeq + 1
       ELSE UNCHANGED <<edOfferSeq, edOffer>>
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts,
        edOpen, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        pendingIntent,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* User toggles selection (for example expanding a :needs_you row while keeping edOffer stable), advancing edInputSeq, recording inputExpected[seq], and marking editorDirty.
EditorToggleSel ==
    /\ edOpen
    /\ inputs < MaxInputs
    /\ LET nextSel == IF edSel = 0 THEN 1 ELSE 0
           nextSeq == edInputSeq + 1
       IN /\ edSel' = nextSel
          /\ edInputSeq' = nextSeq
          /\ inputExpected' = [inputExpected EXCEPT ![nextSeq] = [open |-> edOpen, sel |-> nextSel]]
          /\ inputs' = inputs + 1
          /\ editorDirty' = TRUE
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* User closes or reopens the offer-gated surface. Closing sets wire edOffer = 0 without resetting edOfferSeq (unless Defect = "reused-offer-after-close").
EditorToggleOpen ==
    /\ Defect # "renderer-cache-omits-sel-after-revert"
    /\ inputs < MaxInputs
    /\ edOfferSeq < MaxOffer
    /\ LET nextSeq == edInputSeq + 1
       IN /\ IF edOpen
             THEN /\ edOpen' = FALSE
                  /\ edOffer' = 0
                  /\ edOfferSeq' = IF Defect = "reused-offer-after-close" THEN 0 ELSE edOfferSeq
                  /\ inputExpected' = [inputExpected EXCEPT ![nextSeq] = [open |-> FALSE, sel |-> edSel]]
                  /\ UNCHANGED <<edPinnedVer, edOfferData, edOfferedRows, wakeupPending>>
             ELSE /\ edOpen' = TRUE
                  /\ edPinnedVer' = etsVer
                  /\ edOfferData' = etsData
                  /\ edOfferedRows' = etsOrder
                  /\ edOfferSeq' = edOfferSeq + 1
                  /\ edOffer' = edOfferSeq + 1
                  /\ wakeupPending' = FALSE
                  /\ inputExpected' = [inputExpected EXCEPT ![nextSeq] = [open |-> TRUE, sel |-> edSel]]
          /\ edInputSeq' = nextSeq
          /\ inputs' = inputs + 1
          /\ editorDirty' = TRUE
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts,
        edSel,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* Pure input echo with no material UI change (for example an unbound key): advances edInputSeq without altering MaterialIntentNoSeq and marks editorDirty.
EditorNoopInput ==
    /\ Defect # "renderer-cache-omits-sel-after-revert"
    /\ inputs < MaxInputs
    /\ LET nextSeq == edInputSeq + 1
       IN /\ edInputSeq' = nextSeq
          /\ inputExpected' = [inputExpected EXCEPT ![nextSeq] = [open |-> edOpen, sel |-> edSel]]
          /\ inputs' = inputs + 1
          /\ editorDirty' = TRUE
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* Asynchronous FrameIntent submission from Editor to Renderer.Server: triggered explicitly by editorDirty, a closed-surface store wakeup, or a Renderer refresh request (never by silent ETS polling), capturing compact version keys without copying ETS row payloads.
EditorSubmitIntent ==
    /\ ( \/ editorDirty
         \/ (~edOpen /\ wakeupPending)
         \/ (refreshRequested /\ (~edOpen \/ edPinnedVer = etsVer)) )
    /\ pendingIntent' = CurrentIntent
    /\ editorDirty' = FALSE
    /\ refreshRequested' = IF edOpen /\ edPinnedVer # etsVer THEN refreshRequested ELSE FALSE
    /\ wakeupPending' = IF ~edOpen THEN FALSE ELSE wakeupPending
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* Append a new row ID to the contiguous Install Output stream.
StreamAppend ==
    /\ streamOpen
    /\ streamAppends < MaxStreamAppends
    /\ streamLast' = streamLast + 1
    /\ streamAppends' = streamAppends + 1
    /\ editorDirty' = TRUE
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamPruned,
        pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* Prune the oldest retained row from the bounded Install Output stream.
StreamPrune ==
    /\ streamOpen
    /\ ~streamPruned
    /\ streamLast >= streamFirst
    /\ streamFirst < 1 + MaxStreamAppends
    /\ streamFirst' = streamFirst + 1
    /\ streamPruned' = TRUE
    /\ editorDirty' = TRUE
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamLast, streamAppends,
        pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* ---------------------------------------------------------------------------
\* Renderer built-model cache & per-frontend Adapter.GUI.Caches emission
\* ---------------------------------------------------------------------------

OfferCacheHit(intent) ==
    /\ renCache.present
    /\ renCache.ver = intent.pinnedVer
    /\ renCache.offer = intent.offer
    /\ ( renCache.sel = intent.sel
         \/ Defect = "renderer-cache-omits-sel"
         \/ (Defect = "renderer-cache-omits-sel-after-revert" /\ intent.inputSeq = 1) )
    /\ Defect # "renderer-reads-newer-ets-under-old-offer"

DirectCacheHit(intent) ==
    /\ directCache.present
    /\ directCache.ver = intent.storeVer

IsStaleCacheMiss(intent) ==
    \/ (intent.open /\ ~OfferCacheHit(intent) /\ etsVer # intent.pinnedVer)
    \/ (~DirectCacheHit(intent) /\ etsVer # intent.storeVer)

NeedsEmitFor(f, intent) ==
    \/ needKeyframe[f]
    \/ ~ackBase[f].present
    \/ (ackBase[f].present /\
         ( \/ ackBase[f].open # intent.open
           \/ (intent.open /\ (ackBase[f].ver # intent.pinnedVer
                               \/ ackBase[f].offer # intent.offer
                               \/ ackBase[f].sel # intent.sel
                               \/ (Defect = "renderer-reads-newer-ets-under-old-offer"
                                   /\ (ackBase[f].data # etsData \/ ackBase[f].wireOrder # etsOrder))))
           \/ ackBase[f].directVer # intent.storeVer
           \/ ackBase[f].inputSeq # intent.inputSeq
           \/ ackBase[f].streamOpen # intent.streamOpen
           \/ ackBase[f].streamOffer # intent.streamOffer
           \/ ~SameStream(ackBase[f].streamFirst, ackBase[f].streamLast, intent.streamFirst, intent.streamLast) ))

EmitBlocked(f, intent) ==
    termBlocked[f].present /\ termBlocked[f].intent = MaterialIntent(intent)

\* Cache miss seeing a newer ETS version than intent's pinned/store version: refuse to cache or stamp newer ETS data under an older intent version/offer and ask Editor for a fresh intent.
RendererDeferStaleIntent ==
    /\ pendingIntent.present
    /\ Defect \notin {"renderer-reads-newer-ets-under-old-offer", "cache-miss-stamps-newer-ets-under-intent-ver"}
    /\ IsStaleCacheMiss(pendingIntent)
    /\ \E f \in Frontends : ~inFlight[f].present /\ NeedsEmitFor(f, pendingIntent) /\ ~EmitBlocked(f, pendingIntent)
    /\ pendingIntent' = NoIntent
    /\ refreshRequested' = TRUE
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

EmitFrame(f) ==
    /\ pendingIntent.present
    /\ ~inFlight[f].present
    /\ NeedsEmitFor(f, pendingIntent)
    /\ ~EmitBlocked(f, pendingIntent)
    /\ ( \/ Defect \in {"renderer-reads-newer-ets-under-old-offer", "cache-miss-stamps-newer-ets-under-intent-ver"}
         \/ ~IsStaleCacheMiss(pendingIntent) )
    /\ LET intent == pendingIntent
           isKeyframe == needKeyframe[f]
           effBase ==
               IF isKeyframe /\ Defect # "skip-adapter-reset-on-keyframe"
               THEN EmptyAckBase
               ELSE ackBase[f]
           \* Shared Renderer.Server built-model cache for the offer-gated surface.
           nextRenCache ==
               IF ~intent.open
               THEN NoRenCache
               ELSE IF OfferCacheHit(intent)
                    THEN renCache
                    ELSE [ present |-> TRUE,
                           ver     |-> intent.pinnedVer,
                           offer   |-> intent.offer,
                           sel     |-> intent.sel,
                           data    |-> etsData,
                           order   |-> etsOrder ]
           \* Shared Renderer.Server built-model cache for the direct-ETS surface.
           nextDirectCache ==
               IF DirectCacheHit(intent)
               THEN directCache
               ELSE [ present |-> TRUE,
                      ver     |-> intent.storeVer,
                      data    |-> etsData ]
           builtData == IF nextRenCache.present THEN nextRenCache.data ELSE 0
           builtOrder == IF nextRenCache.present THEN nextRenCache.order ELSE <<1, 2>>
           builtSel == IF nextRenCache.present THEN nextRenCache.sel ELSE 0
           builtDirect == nextDirectCache.data
           \* Wire row IDs must strictly ascend ([1, 2]); emitting persistent IDs in reordered display order [2, 1] fails check_structured_list.
           wireIdsAscending ==
               IF intent.open /\ Defect = "non-monotonic-wire-ids-on-reorder" /\ builtOrder = <<2, 1>>
               THEN FALSE
               ELSE TRUE
           \* Wire command for the offer-gated Category 2 surface.
           surfaceCmd ==
               IF ~intent.open
               THEN IF effBase.present /\ effBase.open
                    THEN IF Defect = "omit-delta-close" THEN "omit" ELSE "hide"
                    ELSE "omit"
               ELSE IF ~effBase.present \/ ~effBase.open
                    THEN "replace"
                    ELSE IF effBase.ver = intent.pinnedVer
                            /\ effBase.offer = intent.offer
                            /\ (effBase.sel = builtSel \/ Defect = "stale-input-seq-echo")
                            /\ effBase.data = builtData
                            /\ effBase.wireOrder = builtOrder
                         THEN "omit"
                         ELSE IF effBase.offer = intent.offer
                                 /\ effBase.ver = intent.pinnedVer
                                 /\ effBase.sel # builtSel
                                 /\ Defect = "same-offer-drops-updated-rows"
                              THEN "meta_only"
                              ELSE "replace"
           \* Wire command for the direct-ETS Category 2 projection.
           directCmd ==
               IF ~effBase.present \/ effBase.directVer # intent.storeVer \/ effBase.directData # builtDirect
               THEN "replace"
               ELSE "omit"
           \* Wire command for Install Output (FLAG_CONTIGUOUS_IDS), matching structured_list_encoder.ex::plan/2 including open zero-row drawers on keyframes, prune-only appends, and combined prune-and-append deltas within the same offer.
           prevSent ==
               IF effBase.present /\ effBase.streamOpen /\ effBase.streamLast >= effBase.streamFirst
               THEN effBase.streamLast
               ELSE 0
           appendStart ==
               IF prevSent + 1 >= intent.streamFirst
               THEN prevSent + 1
               ELSE intent.streamFirst
           appendHasRows ==
               intent.streamLast >= intent.streamFirst /\ appendStart <= intent.streamLast
           streamCmd ==
               IF ~intent.streamOpen
               THEN IF effBase.present /\ effBase.streamOpen THEN "hide" ELSE "omit"
               ELSE IF ~effBase.present \/ ~effBase.streamOpen \/ effBase.streamOffer # intent.streamOffer
                    THEN IF intent.streamLast < intent.streamFirst
                         THEN IF Defect = "omit-empty-open-stream-on-keyframe" THEN "omit" ELSE "replace"
                         ELSE IF Defect = "stream-append-on-keyframe" THEN "append" ELSE "replace"
                    ELSE IF SameStream(effBase.streamFirst, effBase.streamLast, intent.streamFirst, intent.streamLast)
                            /\ effBase.streamFirst = intent.streamFirst
                         THEN "omit"
                         ELSE IF prevSent + 1 >= intent.streamFirst
                                 \/ Defect = "append-gap-after-prune"
                              THEN "append"
                              ELSE "replace"
           appendFrom ==
               IF appendHasRows
               THEN IF Defect = "append-gap-after-prune" /\ prevSent + 1 < intent.streamFirst
                    THEN prevSent + 1
                    ELSE appendStart
               ELSE intent.streamFirst
           nextBase ==
               [ present     |-> TRUE,
                 open        |-> intent.open,
                 ver         |-> intent.pinnedVer,
                 data        |-> builtData,
                 wireOrder   |-> builtOrder,
                 offer       |-> intent.offer,
                 sel         |-> builtSel,
                 directVer   |-> intent.storeVer,
                 directData  |-> builtDirect,
                 inputSeq    |-> intent.inputSeq,
                 streamOpen  |-> intent.streamOpen,
                 streamOffer |-> intent.streamOffer,
                 streamFirst |-> intent.streamFirst,
                 streamLast  |-> intent.streamLast ]
           renderedMatState ==
               <<intent.open, intent.offer, intent.pinnedVer,
                 builtData, builtOrder, builtSel,
                 intent.streamOpen, intent.streamOffer, intent.streamFirst, intent.streamLast,
                 builtDirect>>
           frame ==
               [ present          |-> TRUE,
                 kind             |-> IF isKeyframe THEN "keyframe" ELSE "delta",
                 matIntent        |-> MaterialIntent(intent),
                 matIntentNoSeq   |-> MaterialIntentNoSeq(intent),
                 renderedMatState |-> renderedMatState,
                 open             |-> intent.open,
                 offer            |-> intent.offer,
                 surfaceCmd       |-> surfaceCmd,
                 payloadData      |-> builtData,
                 payloadOrder     |-> builtOrder,
                 payloadSel       |-> builtSel,
                 wireIdsAscending |-> wireIdsAscending,
                 directCmd        |-> directCmd,
                 directData       |-> builtDirect,
                 inputSeq         |-> intent.inputSeq,
                 streamCmd        |-> streamCmd,
                 streamOpen       |-> intent.streamOpen,
                 streamOffer      |-> intent.streamOffer,
                 appendHasRows    |-> appendHasRows,
                 appendFrom       |-> appendFrom,
                 streamFirst      |-> intent.streamFirst,
                 streamLast       |-> intent.streamLast,
                 nextBase         |-> nextBase ]
       IN /\ renCache' = nextRenCache
          /\ directCache' = nextDirectCache
          /\ inFlight' = [inFlight EXCEPT ![f] = frame]
          /\ IF Defect = "commit-adapter-cache-before-ack"
             THEN ackBase' = [ackBase EXCEPT ![f] = nextBase]
             ELSE UNCHANGED ackBase
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        connEpoch, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch, faults
       >>

\* ---------------------------------------------------------------------------
\* Frontend settlement, clicks, & fault actions
\* ---------------------------------------------------------------------------

\* Frontend commits frame atomically (wiping Chrome on keyframe first) and replies frame_applied; BEAM AckLease promotes ackBase[f].
FrameApplied(f) ==
    /\ inFlight[f].present
    /\ (Defect # "renderer-cache-omits-sel-after-revert" \/ inFlight[f].inputSeq # 1 \/ edInputSeq = 2)
    /\ LET fr == inFlight[f]
           baseCli == IF fr.kind = "keyframe" THEN DefaultClient ELSE cli[f]
           afterSurface ==
               CASE fr.surfaceCmd = "omit" ->
                        baseCli
                 [] fr.surfaceCmd = "hide" ->
                        [baseCli EXCEPT !.open = FALSE, !.offer = 0, !.data = 0, !.wireOrder = <<1, 2>>, !.sel = 0, !.rowSel = 0]
                 [] fr.surfaceCmd = "meta_only" ->
                        IF fr.kind = "keyframe"
                        THEN [baseCli EXCEPT !.open = TRUE, !.offer = fr.offer, !.data = 0, !.wireOrder = <<1, 2>>, !.sel = fr.payloadSel, !.rowSel = 0]
                        ELSE [baseCli EXCEPT !.open = TRUE, !.offer = fr.offer, !.sel = fr.payloadSel]
                 [] fr.surfaceCmd = "replace" ->
                        [baseCli EXCEPT !.open = TRUE, !.offer = fr.offer, !.data = fr.payloadData, !.wireOrder = fr.payloadOrder, !.sel = fr.payloadSel, !.rowSel = fr.payloadSel, !.wireIdsValid = baseCli.wireIdsValid /\ fr.wireIdsAscending]
           afterDirect ==
               IF fr.directCmd = "replace"
               THEN [afterSurface EXCEPT !.directData = fr.directData]
               ELSE afterSurface
           \* Apply Install Output (FLAG_CONTIGUOUS_IDS) stream command matching chrome/drawers.rs::stage_structured_list and append_rows: prune rows < first_retained_id first, then check continuity against surviving rows (or exact first_retained_id when no rows survive).
           heldNonEmpty == afterDirect.streamLast >= afterDirect.streamFirst
           keptFirst ==
               IF heldNonEmpty /\ afterDirect.streamFirst > fr.streamFirst
               THEN afterDirect.streamFirst
               ELSE fr.streamFirst
           keptLast == afterDirect.streamLast
           keptNonEmpty == heldNonEmpty /\ keptLast >= keptFirst
           expectedAppend ==
               IF keptNonEmpty
               THEN keptLast + 1
               ELSE fr.streamFirst
           appendValid ==
               /\ fr.kind # "keyframe"
               /\ afterDirect.streamOpen
               /\ afterDirect.streamOffer = fr.streamOffer
               /\ fr.streamFirst > 0
               /\ (~fr.appendHasRows \/ (fr.appendFrom >= fr.streamFirst /\ fr.appendFrom = expectedAppend))
           afterStream ==
               CASE fr.streamCmd = "omit" ->
                        afterDirect
                 [] fr.streamCmd = "hide" ->
                        [afterDirect EXCEPT !.streamOpen = FALSE, !.streamOffer = 0, !.streamFirst = 1, !.streamLast = 0]
                 [] fr.streamCmd = "replace" ->
                        [afterDirect EXCEPT !.streamOpen = TRUE, !.streamOffer = fr.streamOffer, !.streamFirst = fr.streamFirst, !.streamLast = fr.streamLast]
                 [] fr.streamCmd = "append" ->
                        IF ~appendValid
                        THEN [afterDirect EXCEPT !.streamValid = FALSE]
                        ELSE IF fr.appendHasRows
                             THEN [afterDirect EXCEPT
                                      !.streamFirst = IF keptNonEmpty THEN keptFirst ELSE fr.appendFrom,
                                      !.streamLast = fr.streamLast]
                             ELSE [afterDirect EXCEPT
                                      !.streamFirst = IF keptNonEmpty THEN keptFirst ELSE fr.streamFirst,
                                      !.streamLast = IF keptNonEmpty THEN keptLast ELSE fr.streamFirst - 1]
           finalCli == [afterStream EXCEPT !.inputSeq = fr.inputSeq]
       IN /\ cli' = [cli EXCEPT ![f] = finalCli]
          /\ ackBase' = [ackBase EXCEPT ![f] = fr.nextBase]
          /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
          /\ needKeyframe' = [needKeyframe EXCEPT ![f] = FALSE]
          /\ termBlocked' = [termBlocked EXCEPT ![f] = NoBlock]
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, queuedClick, clicks, clickMismatch, faults
       >>

\* User clicks wire row 1 on frontend f, queuing surface_action(offer, row_id = 1) tagged with the displayed logical key.
FrontendClick(f) ==
    /\ cli[f].open
    /\ clicks < 1
    /\ ~queuedClick[f].present
    /\ queuedClick' =
           [queuedClick EXCEPT ![f] =
               [ present  |-> TRUE,
                 offer    |-> cli[f].offer,
                 rowId    |-> 1,
                 seenKey  |-> cli[f].wireOrder[1],
                 seenData |-> cli[f].data ]]
    /\ clicks' = clicks + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, clickMismatch, faults
       >>

\* Editor receives queued surface_action(offer, row_id); if offer matches edOffer, wire row_id must resolve to the exact logical key and data the user saw.
EditorHandleClick(f) ==
    /\ queuedClick[f].present
    /\ LET act == queuedClick[f]
           accepted == edOpen /\ act.offer = edOffer
           mismatch == accepted /\ (edOfferedRows[act.rowId] # act.seenKey \/ edOfferData # act.seenData)
       IN /\ queuedClick' = [queuedClick EXCEPT ![f] = NoClick]
          /\ clickMismatch' = (clickMismatch \/ mismatch)
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, inFlight, needKeyframe, termBlocked, cli, clicks, faults
       >>

\* Delta window_ref_miss: frontend discards frame (cli[f] unchanged) and BEAM recovers with a targeted delta.
FrameWindowRefMiss(f) ==
    /\ inFlight[f].present
    /\ inFlight[f].kind = "delta"
    /\ faults < MaxFaults
    /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
    /\ faults' = faults + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, needKeyframe, termBlocked, cli, queuedClick, clicks, clickMismatch
       >>

\* Retryable frame_rejected: Chrome unchanged, BEAM resets ackBase[f] (unless defective) and requests a keyframe.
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
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, termBlocked, cli, queuedClick, clicks, clickMismatch
       >>

\* Terminal resource_policy rejection: Chrome unchanged, RejectionState records failed material intent (excluding inputSeq).
FrameRejectedTerm(f) ==
    /\ inFlight[f].present
    /\ faults < MaxFaults
    /\ LET fr == inFlight[f]
       IN /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
          /\ termBlocked' =
                 [termBlocked EXCEPT ![f] =
                     [ present          |-> TRUE,
                       intent           |-> fr.matIntent,
                       intentNoSeq      |-> fr.matIntentNoSeq,
                       renderedMatState |-> fr.renderedMatState ]]
          /\ faults' = faults + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, ackBase, needKeyframe, cli, queuedClick, clicks, clickMismatch
       >>

\* New frontend connection (reset_after_ready(:new_connection) / replace_connection): advances connEpoch[f] and wipes client Chrome, BEAM baseline, and terminal rejection for f only.
FrontendNewConnection(f) ==
    /\ faults < MaxFaults
    /\ connEpoch' = [connEpoch EXCEPT ![f] = @ + 1]
    /\ cli' = [cli EXCEPT ![f] = DefaultClient]
    /\ ackBase' =
           IF Defect = "skip-adapter-reset-on-keyframe"
           THEN ackBase
           ELSE [ackBase EXCEPT ![f] = EmptyAckBase]
    /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
    /\ needKeyframe' = [needKeyframe EXCEPT ![f] = TRUE]
    /\ termBlocked' = [termBlocked EXCEPT ![f] = NoBlock]
    /\ queuedClick' = [queuedClick EXCEPT ![f] = NoClick]
    /\ faults' = faults + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        clicks, clickMismatch
       >>

\* In-place reset (reset_after_ready(:in_place_reset) / reset_probe on same connection; Model::reset_connection): keeps connEpoch[f] unchanged, invalidates wire baseline, and requests keyframe for f only while preserving the last committed view cli[f] and any active terminal rejection.
FrontendInPlaceReset(f) ==
    /\ faults < MaxFaults
    /\ cli' =
           IF Defect = "in-place-reset-clears-view"
           THEN [cli EXCEPT ![f] = DefaultClient]
           ELSE cli
    /\ ackBase' =
           IF Defect = "skip-adapter-reset-on-keyframe"
           THEN ackBase
           ELSE [ackBase EXCEPT ![f] = EmptyAckBase]
    /\ inFlight' = [inFlight EXCEPT ![f] = NoFrame]
    /\ needKeyframe' = [needKeyframe EXCEPT ![f] = TRUE]
    /\ termBlocked' =
           IF Defect = "in-place-reset-clears-terminal-block"
           THEN [termBlocked EXCEPT ![f] = NoBlock]
           ELSE termBlocked
    /\ faults' = faults + 1
    /\ UNCHANGED <<
        storeEpoch, storeRev, storeData, storeOrder, etsVer, etsData, etsOrder, etsPending,
        verData, verOrder, nextData, writes, restarts, wakeupPending,
        edOpen, edPinnedVer, edOfferSeq, edOffer, edOfferData, edOfferedRows, edSel, edInputSeq, inputExpected, inputs,
        streamOpen, streamOffer, streamFirst, streamLast, streamAppends, streamPruned,
        editorDirty, pendingIntent, refreshRequested,
        renCache, directCache,
        connEpoch, queuedClick, clicks, clickMismatch
       >>

Next ==
    \/ StoreWrite
    \/ StoreWriteBegin
    \/ StoreWriteFinish
    \/ StoreRestart
    \/ EditorBindCatalog
    \/ EditorToggleSel
    \/ EditorToggleOpen
    \/ EditorNoopInput
    \/ EditorSubmitIntent
    \/ StreamAppend
    \/ StreamPrune
    \/ RendererDeferStaleIntent
    \/ \E f \in Frontends :
           \/ EmitFrame(f)
           \/ FrameApplied(f)
           \/ FrontendClick(f)
           \/ EditorHandleClick(f)
           \/ FrameWindowRefMiss(f)
           \/ FrameRejectedRetry(f)
           \/ FrameRejectedTerm(f)
           \/ FrontendNewConnection(f)
           \/ FrontendInPlaceReset(f)

\* Healthy pipeline fairness: once bounded writes, inputs, restarts, and faults stop, catalog binding, intent submission, stale-intent deferral, frame emission, healthy settlement, and click handling make progress.
Fairness ==
    /\ WF_vars(StoreWriteFinish)
    /\ WF_vars(EditorBindCatalog)
    /\ WF_vars(EditorSubmitIntent)
    /\ WF_vars(RendererDeferStaleIntent)
    /\ \A f \in Frontends :
           /\ WF_vars(EmitFrame(f))
           /\ WF_vars(FrameApplied(f))
           /\ WF_vars(EditorHandleClick(f))

\* The publication checks use the same entry module for the runner but keep the two transition graphs independent.
Publication == INSTANCE ExtensionPublication
AllVars == <<vars, publication>>
Spec == (Init /\ publication = 0) /\ [][Next /\ UNCHANGED publication]_AllVars /\ Fairness

ExtensionInit == Init /\ Publication!PublicationInit

ExtensionNext(slice) ==
    /\ UNCHANGED vars
    /\ IF slice \in {"activation", "owner"}
       THEN Publication!LifecycleNext(slice)
       ELSE Publication!ProjectionNext(slice)

ExtensionProjection == ExtensionInit /\ [][ExtensionNext("batch")]_AllVars /\ Publication!RenderFairness
ExtensionControls == ExtensionInit /\ [][ExtensionNext("controls")]_AllVars /\ Publication!RenderFairness
ExtensionVisibility == ExtensionInit /\ [][ExtensionNext("visibility")]_AllVars /\ Publication!RenderFairness
ExtensionActivation == ExtensionInit /\ [][ExtensionNext("activation")]_AllVars /\ Publication!RenderFairness
ExtensionOwner == ExtensionInit /\ [][ExtensionNext("owner")]_AllVars /\ Publication!RenderFairness

ExtensionExactSemanticReplacement == Publication!ExactSemanticReplacement
ExtensionRejectedBatchPreservesPublication == Publication!RejectedBatchPreservesPublication
ExtensionNoTornProjection == Publication!NoTornProjection
ExtensionNativePresentationPreservesCards == Publication!NativePresentationPreservesCards
ExtensionExactClick == Publication!ExactClick
ExtensionOfferedClickAdmitted == Publication!OfferedClickAdmitted
ExtensionCallbackStartsExactTarget == Publication!CallbackStartsExactTarget
ExtensionLateSourceIsInert == Publication!LateSourceIsInert
ExtensionLateResultIsInert == Publication!LateResultIsInert
ExtensionChildRestartKeepsRows == Publication!ChildRestartKeepsRows
ExtensionEditorIsolation == Publication!EditorIsolation
ExtensionOwnerLossIsClean == Publication!OwnerLossIsClean
ExtensionIdleConvergence == Publication!IdleConvergence

\* Startup checks the decision and local finalization before the other publication slices begin.
Startup == INSTANCE ExtensionStartup WITH startup <- publication
ExtensionStartup == (Init /\ Startup!Init) /\ [][UNCHANGED vars /\ Startup!Next]_AllVars

StartupRegistryAndSidebarRequireAcceptance == Startup!RegistryAndSidebarRequireAcceptance
StartupReadyFollowsLocalCommit == Startup!ReadyFollowsLocalCommit
StartupDecisionChecksExactPeers == Startup!DecisionChecksExactPeers
StartupCallbackFollowsLocalCommit == Startup!CallbackFollowsLocalCommit
StartupWakeRequiresReady == Startup!WakeRequiresReady
StartupReplyRequiresReady == Startup!ReplyRequiresReady
StartupRecoveryRequiresReady == Startup!RecoveryRequiresReady
StartupStaleWorkIsInert == Startup!StaleWorkIsInert

\* The surface-7 admission slices reuse the otherwise frozen publication slot.
Sidebar == INSTANCE SidebarAdmission WITH sidebar <- publication
SidebarInit(slice) == Init /\ Sidebar!Init(slice)
SidebarNext(slice) == UNCHANGED vars /\ Sidebar!Next(slice)

SidebarSwitch == SidebarInit("switch") /\ [][SidebarNext("switch")]_AllVars
SidebarLifetime == SidebarInit("lifetime") /\ [][SidebarNext("lifetime")]_AllVars
SidebarFilter == SidebarInit("filter") /\ [][SidebarNext("filter")]_AllVars
SidebarAck == SidebarInit("ack") /\ [][SidebarNext("ack")]_AllVars
SidebarControls == SidebarInit("controls") /\ [][SidebarNext("controls")]_AllVars

SidebarExactAction == Sidebar!ExactAction
SidebarOfferedActionAdmitted == Sidebar!OfferedActionAdmitted
SidebarExitActionAdmitted == Sidebar!ExitActionAdmitted
SidebarOnlyExactAck == Sidebar!OnlyExactAck
SidebarFocusRestored == Sidebar!FocusRestored

Shortcut == INSTANCE FocusedSidebarAdmission WITH shortcut <- publication
ShortcutNext == UNCHANGED vars /\ Shortcut!Next
ShortcutInit(slice) == Init /\ Shortcut!Init(slice)
ShortcutFairness == WF_AllVars(ShortcutNext)

ShortcutFocus == ShortcutInit("focus") /\ [][ShortcutNext]_AllVars /\ ShortcutFairness
ShortcutAck == ShortcutInit("ack") /\ [][ShortcutNext]_AllVars /\ ShortcutFairness
ShortcutOwners == ShortcutInit("owners") /\ [][ShortcutNext]_AllVars /\ ShortcutFairness
ShortcutCards == ShortcutInit("cards") /\ [][ShortcutNext]_AllVars /\ ShortcutFairness

ShortcutFirstExact == Shortcut!FirstExact
ShortcutOwnerExclusive == Shortcut!OwnerExclusive
ShortcutFreshExact == Shortcut!FreshExact
ShortcutPointerSameTarget == Shortcut!PointerSameTarget
ShortcutOnlyExactAck == Shortcut!OnlyExactAck
ShortcutFinished == Shortcut!Finished

\* ---------------------------------------------------------------------------
\* Safety invariants & action properties
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ storeEpoch \in Epochs
    /\ storeRev \in Revs
    /\ storeData \in DataVals
    /\ storeOrder \in Orders
    /\ etsVer \in Vers
    /\ etsData \in DataVals
    /\ etsOrder \in Orders
    /\ etsPending \in BOOLEAN
    /\ nextData \in DataVals
    /\ writes \in 0..MaxWrites
    /\ restarts \in 0..MaxRestarts
    /\ wakeupPending \in BOOLEAN
    /\ edOpen \in BOOLEAN
    /\ edPinnedVer \in Vers
    /\ edOfferSeq \in 0..MaxOffer
    /\ edOffer \in 0..MaxOffer
    /\ edOfferData \in DataVals
    /\ edOfferedRows \in Orders
    /\ edSel \in SelVals
    /\ edInputSeq \in 0..MaxInputs
    /\ inputs \in 0..MaxInputs
    /\ streamOpen \in BOOLEAN
    /\ streamOffer \in 0..2
    /\ streamFirst \in StreamFirstVals
    /\ streamLast \in StreamLastVals
    /\ streamAppends \in 0..MaxStreamAppends
    /\ streamPruned \in BOOLEAN
    /\ editorDirty \in BOOLEAN
    /\ pendingIntent.present \in BOOLEAN
    /\ refreshRequested \in BOOLEAN
    /\ renCache.present \in BOOLEAN
    /\ directCache.present \in BOOLEAN
    /\ clicks \in 0..1
    /\ clickMismatch \in BOOLEAN
    /\ faults \in 0..MaxFaults
    /\ \A f \in Frontends :
           /\ connEpoch[f] \in 1..(1 + MaxFaults)
           /\ ackBase[f].present \in BOOLEAN
           /\ inFlight[f].present \in BOOLEAN
           /\ termBlocked[f].present \in BOOLEAN
           /\ needKeyframe[f] \in BOOLEAN
           /\ queuedClick[f].present \in BOOLEAN
           /\ cli[f].open \in BOOLEAN
           /\ cli[f].offer \in 0..MaxOffer
           /\ cli[f].data \in DataVals
           /\ cli[f].wireOrder \in Orders
           /\ cli[f].wireIdsValid \in BOOLEAN
           /\ cli[f].sel \in SelVals
           /\ cli[f].rowSel \in SelVals
           /\ cli[f].directData \in DataVals
           /\ cli[f].inputSeq \in 0..MaxInputs
           /\ cli[f].streamOpen \in BOOLEAN
           /\ cli[f].streamOffer \in 0..2
           /\ cli[f].streamFirst \in StreamFirstVals
           /\ cli[f].streamLast \in StreamLastVals
           /\ cli[f].streamValid \in BOOLEAN

\* Atomic ETS reads and Renderer caches never pair a version with mismatched payload or row order. Falsified by bugs/split-ets-keys-torn-read.cfg and bugs/cache-miss-stamps-newer-ets-under-intent-ver.cfg.
NoTornSnapshot ==
    ~etsPending =>
        /\ edOfferData = verData[edPinnedVer]
        /\ edOfferedRows = verOrder[edPinnedVer]
        /\ (renCache.present =>
               /\ renCache.data = verData[renCache.ver]
               /\ renCache.order = verOrder[renCache.ver])
        /\ (directCache.present =>
               directCache.data = verData[directCache.ver])

\* A restarted store's {epoch, 1} never collides with a cached {epoch, 1} holding older data or row order. Falsified by bugs/no-epoch-on-restart.cfg.
NoStaleCacheAfterRestart ==
    /\ (~etsPending /\ renCache.present /\ renCache.ver = etsVer) =>
           (renCache.data = etsData /\ renCache.order = etsOrder)
    /\ (~etsPending /\ directCache.present /\ directCache.ver = etsVer) =>
           directCache.data = etsData
    /\ \A f \in Frontends :
           /\ (~etsPending /\ ackBase[f].present /\ ackBase[f].open /\ ackBase[f].ver = etsVer) =>
                  (ackBase[f].data = etsData /\ ackBase[f].wireOrder = etsOrder)
           /\ (~etsPending /\ ackBase[f].present /\ ackBase[f].directVer = etsVer) =>
                  ackBase[f].directData = etsData

\* Whenever no frame is in flight and ackBase[f] is populated, the frontend's committed Chrome matches BEAM's ackBase[f] exactly (including open zero-row drawers). Falsified by commit-adapter-cache-before-ack, skip-adapter-reset-on-keyframe, omit-delta-close, and omit-empty-open-stream-on-keyframe.
FrontendMatchesAckBase ==
    \A f \in Frontends :
        (~inFlight[f].present /\ ackBase[f].present) =>
            /\ cli[f].open = ackBase[f].open
            /\ (ackBase[f].open =>
                  /\ cli[f].offer = ackBase[f].offer
                  /\ cli[f].data = ackBase[f].data
                  /\ cli[f].wireOrder = ackBase[f].wireOrder
                  /\ cli[f].sel = ackBase[f].sel)
            /\ cli[f].directData = ackBase[f].directData
            /\ cli[f].streamOpen = ackBase[f].streamOpen
            /\ cli[f].streamOffer = ackBase[f].streamOffer
            /\ SameStream(cli[f].streamFirst, cli[f].streamLast, ackBase[f].streamFirst, ackBase[f].streamLast)

\* Wire row IDs on every structured list frame strictly ascend ([1, 2]) so check_structured_list never rejects reordered rows. Falsified by bugs/non-monotonic-wire-ids-on-reorder.cfg.
WireRowIdsAscending ==
    \A f \in Frontends : cli[f].wireIdsValid

\* A frontend surface_action(offer, row_id) accepted by the Editor always targets the exact logical session and catalog snapshot the user saw at that wire row, even across reorders and queued clicks. Falsified by renderer-reads-newer-ets-under-old-offer, reused-offer-after-close, and reorder-without-offer-bump.
ActionMatchesDisplayedRow ==
    /\ ~clickMismatch
    /\ \A f \in Frontends :
           (cli[f].open /\ edOpen /\ cli[f].offer = edOffer) =>
               (cli[f].wireOrder = edOfferedRows /\ cli[f].data = edOfferData)

\* Expanding or mutating row content while keeping the same offer must deliver replacement rows, never leaving rowSel stale behind header sel. Falsified by bugs/same-offer-drops-updated-rows.cfg.
NoSilentRowDropOnSameOffer ==
    \A f \in Frontends :
        cli[f].open => cli[f].rowSel = cli[f].sel

\* Every committed input_seq must match the exact surface open/selection state recorded for that sequence in inputExpected, even when newer inputs are already pending on the Editor. Falsified by bugs/stale-input-seq-echo.cfg, bugs/renderer-cache-omits-sel.cfg, and bugs/stale-input-ack-after-sel-revert.cfg.
InputSeqCausality ==
    \A f \in Frontends :
        cli[f].inputSeq > 0 =>
            LET exp == inputExpected[cli[f].inputSeq]
            IN /\ cli[f].open = exp.open
               /\ (exp.open => cli[f].sel = exp.sel)

\* Install Output append streams never violate FLAG_CONTIGUOUS_IDS continuity or send replace_rows = 2 on a keyframe. Falsified by bugs/stream-append-on-keyframe.cfg.
StreamExactDelivery ==
    \A f \in Frontends : cli[f].streamValid

\* Reconnecting or resetting one frontend never mutates any sibling frontend's cache, Chrome, or queued clicks.
ConnectionScopedReset ==
    [][\A f \in Frontends :
         (FrontendNewConnection(f) \/ FrontendInPlaceReset(f)) =>
             \A g \in Frontends \ {f} :
                 /\ connEpoch'[g] = connEpoch[g]
                 /\ cli'[g] = cli[g]
                 /\ ackBase'[g] = ackBase[g]
                 /\ inFlight'[g] = inFlight[g]
                 /\ needKeyframe'[g] = needKeyframe[g]
                 /\ termBlocked'[g] = termBlocked[g]
                 /\ queuedClick'[g] = queuedClick[g]]_vars

\* An in-place reset (reset_probe) invalidates the wire baseline while preserving any active terminal rejection. Falsified by bugs/in-place-reset-clears-terminal-block.cfg.
InPlaceResetPreservesTerminalBlock ==
    [][\A f \in Frontends :
         FrontendInPlaceReset(f) => termBlocked'[f] = termBlocked[f]]_vars

\* An in-place reset (reset_probe / Model::reset_connection) preserves the frontend's last committed view until a replacement keyframe publishes. Falsified by bugs/in-place-reset-clears-view.cfg.
InPlaceResetPreservesView ==
    [][\A f \in Frontends :
         FrontendInPlaceReset(f) => cli'[f] = cli[f]]_vars

\* A pure input_seq echo never reopens a terminally rejected material intent. Falsified by bugs/input-echo-reopens-terminal-reject.cfg.
TerminalRejectionStandsOnInputEcho ==
    [][\A f \in Frontends :
         (termBlocked[f].present /\ EmitFrame(f)) =>
             MaterialIntentNoSeq(pendingIntent) # termBlocked[f].intentNoSeq]_vars

\* ---------------------------------------------------------------------------
\* Liveness property (sustained eventual convergence)
\* ---------------------------------------------------------------------------

Converged(f) ==
    /\ ~inFlight[f].present
    /\ ~needKeyframe[f]
    /\ cli[f].open = edOpen
    /\ (edOpen =>
          /\ cli[f].offer = edOffer
          /\ cli[f].data = storeData
          /\ cli[f].wireOrder = storeOrder
          /\ cli[f].sel = edSel
          /\ cli[f].rowSel = edSel)
    /\ cli[f].directData = storeData
    /\ cli[f].inputSeq = edInputSeq
    /\ cli[f].streamOpen = streamOpen
    /\ cli[f].streamOffer = streamOffer
    /\ SameStream(cli[f].streamFirst, cli[f].streamLast, streamFirst, streamLast)

LegitimatelyBlocked(f) ==
    /\ ~inFlight[f].present
    /\ termBlocked[f].present
    /\ termBlocked[f].renderedMatState = AuthoritativeMaterialState

\* Once bounded writes, inputs, restarts, and faults stop, every frontend eventually reaches and remains in either exact authoritative convergence or a legitimate terminal halt whose rejected material snapshot matches the current authoritative material state. Falsified by bugs/intent-omits-store-version.cfg, bugs/intent-omits-store-version-after-settled.cfg, and bugs/missing-store-wakeup.cfg.
Progress ==
    <>[](\A f \in Frontends : Converged(f) \/ LegitimatelyBlocked(f))

=============================================================================
